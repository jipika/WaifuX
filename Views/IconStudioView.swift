import AppKit
import Kingfisher
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 图标工坊主工作台（WaifuX 原生 Liquid Glass 设计）

struct IconStudioView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    var isVisible: Bool = true
    var onOpenSettings: () -> Void

    @Environment(\.mainTopBarContentPadding) private var topBarPadding
    @State private var isEditingAliasPopover = false
    @State private var aliasDraftText = ""
    @State private var isStageDropTargeted = false

    private let iconGridColumns = [
        GridItem(.adaptive(minimum: 148, maximum: 186), spacing: 16),
    ]

    var body: some View {
        ZStack {
            IconStudioAtmosphereBackground()
                .drawingGroup(opaque: true)
                .allowsHitTesting(false)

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
            .padding(.horizontal, 28)
            .padding(.bottom, 20)

            if let banner = viewModel.statusBannerMessage {
                VStack {
                    Spacer()
                    statusToastBanner(
                        message: banner,
                        isError: viewModel.statusBannerIsError,
                        isBusy: viewModel.isProgressBannerActive
                    )
                    .padding(.bottom, viewModel.isBatchMode ? 84 : 24)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(20)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.isBatchMode)
        .animation(.easeInOut(duration: 0.2), value: viewModel.statusBannerMessage)
        .onAppear {
            if isVisible {
                viewModel.activateIfNeeded()
            }
        }
        .onChange(of: isVisible) { _, visible in
            if visible {
                viewModel.activateIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if isVisible {
                viewModel.refreshAppManagementPermissionStatus(silent: true)
            }
        }
    }

    // MARK: - 主界面布局：编辑式页头 + 悬浮 Dock 托盘 + 开放分栏舞台

    private var mainStudioContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            studioEditorialHeader

            if viewModel.needsAppManagementBanner {
                appManagementPermissionBanner
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            IconStudioDockPreviewBar(
                viewModel: viewModel,
                isBatchPreviewMode: false,
                onOpenSettings: onOpenSettings
            )

            HStack(alignment: .top, spacing: 22) {
                leftApplicationsPanel
                    .frame(width: 264)
                    .frame(maxHeight: .infinity)

                rightIconStagePanel
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeInOut(duration: 0.2), value: viewModel.needsAppManagementBanner)
    }

    // MARK: - App 管理（TCC）权限引导条

    private var appManagementPermissionBanner: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "app.badge.checkmark")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color(hex: "FF9F43"))
                .frame(width: 34, height: 34)
                .background(
                    Circle()
                        .fill(Color(hex: "FF9F43").opacity(0.14))
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(t("iconStudio.permission.appManagementTitle"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))

                Text(t("iconStudio.permission.appManagementSubtitle"))
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.66))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if viewModel.appManagementStatus == .notDetermined {
                    Button {
                        viewModel.requestAppManagementPermission()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "lock.open.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(t("iconStudio.permission.requestButton"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white.opacity(0.96))
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .contentShape(Capsule(style: .continuous))
                        .detailPrimaryGlassButtonChrome(tint: Color(hex: "FF9F43").opacity(0.24))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }

                Button {
                    viewModel.openAppManagementSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(t("iconStudio.permission.openSettingsButton"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.94))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .contentShape(Capsule(style: .continuous))
                    .detailGlassCapsuleChrome(
                        tint: viewModel.appManagementStatus == .notDetermined ? nil : Color(hex: "FF9F43").opacity(0.20),
                        level: .regular
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    viewModel.refreshAppManagementPermissionStatus(silent: false)
                } label: {
                    Text(t("iconStudio.permission.recheckButton"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .contentShape(Capsule(style: .continuous))
                        .detailGlassCapsuleChrome(level: .regular)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .glassContainer(spacing: 8)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .liquidGlassSurface(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous), lightweight: true)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color(hex: "FF9F43").opacity(0.32), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }

    // MARK: - 顶部编辑式标题与浮动玻璃控制组

    private var studioEditorialHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                Text(t("settings.iconStudio"))
                    .font(.system(size: 32, weight: .bold, design: .serif))
                    .tracking(-0.5)
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)

                Button(action: onOpenSettings) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(quotaDotColor)
                            .frame(width: 5.5, height: 5.5)
                        Text(quotaBadgeText)
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .liquidGlassSurface(.subtle, in: Capsule(style: .continuous), lightweight: true)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(t("iconStudio.dockPreview.openApiSettings"))
            }

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                if !viewModel.outdatedRecords.isEmpty {
                    Button {
                        viewModel.restoreAllOutdatedIcons()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(String(format: t("iconStudio.action.restoreOutdated"), viewModel.outdatedRecords.count))
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white.opacity(0.96))
                        .padding(.horizontal, 13)
                        .frame(height: 38)
                        .detailGlassCapsuleChrome(tint: Color(hex: "FF9F43").opacity(0.18), level: .regular)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }

                Button {
                    viewModel.triggerManualDockRefresh()
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: "arrow.clockwise",
                        foreground: .white.opacity(0.92),
                        fontSize: 14,
                        frameSide: 38
                    )
                    .detailGlassCircleChrome(level: .regular)
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.action.refreshDock"))

                Button(action: onOpenSettings) {
                    DetailSheetCircleIconLabel(
                        systemName: "slider.horizontal.3",
                        foreground: .white.opacity(0.92),
                        fontSize: 14,
                        frameSide: 38
                    )
                    .detailGlassCircleChrome(level: .regular)
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.dockPreview.openApiSettings"))

                Button {
                    viewModel.enterBatchMode()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(
                            viewModel.isMultiSelectMode && !viewModel.multiSelectedAppIDs.isEmpty
                                ? String(format: t("iconStudio.action.batchModeCount"), viewModel.multiSelectedAppIDs.count)
                                : t("iconStudio.action.batchMode")
                        )
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.96))
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.15))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .glassContainer(spacing: 10)
        }
    }

    // MARK: - 左侧通透玻璃应用导轨

    private var leftApplicationsPanel: some View {
        VStack(spacing: 10) {
            // 搜索框 + 多选切换
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))

                    TextField(t("iconStudio.searchAppsPlaceholder"), text: $viewModel.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))

                    if !viewModel.searchText.isEmpty {
                        Button {
                            viewModel.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 36)
                .liquidGlassSurface(.regular, in: Capsule(style: .continuous), lightweight: true)
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                )

                Button {
                    viewModel.toggleMultiSelectMode()
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: viewModel.isMultiSelectMode ? "checkmark.circle.fill" : "checkmark.circle",
                        foreground: .white.opacity(viewModel.isMultiSelectMode ? 0.98 : 0.78),
                        fontSize: 15,
                        frameSide: 36
                    )
                    .detailGlassCircleChrome(
                        tint: viewModel.isMultiSelectMode ? Color.white.opacity(0.16) : nil,
                        level: .regular
                    )
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.action.multiSelect"))
            }

            // 筛选胶囊行
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(IconAppListFilter.allCases) { filter in
                        let isActive = viewModel.appFilter == filter
                        Button {
                            viewModel.appFilter = filter
                        } label: {
                            Text(t(filter.titleKey))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(isActive ? 0.96 : 0.62))
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .frame(height: 28)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(Color.white.opacity(isActive ? 0.16 : 0.04))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(
                                            LinearGradient(
                                                colors: [
                                                    Color.white.opacity(isActive ? 0.30 : 0.09),
                                                    Color.white.opacity(isActive ? 0.08 : 0.03),
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 0.6
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if viewModel.appFilter == .folders {
                Button {
                    viewModel.addFolderViaPanel()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                        Text(t("iconStudio.action.addFolder"))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .detailGlassCapsuleChrome(level: .regular)
                }
                .buttonStyle(.plain)
            }

            // 本地应用列表
            if viewModel.isDiscoveringApps && viewModel.allApps.isEmpty {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(viewModel.filteredApps) { app in
                            localAppRowView(for: app)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if viewModel.isMultiSelectMode {
                multiSelectFooterBar
            }
        }
        .padding(14)
        .liquidGlassSurface(
            .subtle,
            tint: Color.black.opacity(0.20),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous),
            lightweight: true
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.18), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.6
                )
                .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private func localAppRowView(for app: LocalAppTarget) -> some View {
        let isSelected = viewModel.selectedAppID == app.id
        let isChecked = viewModel.multiSelectedAppIDs.contains(app.id)
        let alias = IconStudioAliasStore.shared.effectiveDisplayAlias(for: app)

        LocalAppRowView(
            app: app,
            icon: viewModel.iconImage(for: app),
            iconRevision: viewModel.iconRevision,
            alias: alias,
            isSelected: isSelected,
            isMultiSelectMode: viewModel.isMultiSelectMode,
            isChecked: isChecked,
            onTap: {
                if viewModel.isMultiSelectMode {
                    viewModel.toggleMultiSelectApp(app)
                } else {
                    viewModel.selectApp(app)
                }
            }
        )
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
                aliasDraftText = alias ?? ""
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
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.86))
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .detailGlassCapsuleChrome(level: .regular)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                viewModel.enterBatchMode()
            } label: {
                Text(String(format: t("iconStudio.action.batchSelected"), viewModel.multiSelectedAppIDs.count))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                    .padding(.horizontal, 13)
                    .frame(height: 30)
                    .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.15))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(viewModel.multiSelectedAppIDs.isEmpty)
            .opacity(viewModel.multiSelectedAppIDs.isEmpty ? 0.45 : 1)
        }
        .glassContainer(spacing: 8)
        .padding(.top, 4)
    }

    // MARK: - 右侧开放式图标舞台（无重边框嵌套，直接呼吸在氛围背景之上）

    private var rightIconStagePanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let app = viewModel.selectedApp {
                selectedAppHeader(app)
                sourceAndStyleBar(app)
                stageBodyContent(app)
            } else {
                Spacer()
                Text(t("iconStudio.empty.selectApp"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.48))
                    .frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding(isStageDropTargeted ? 14 : 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if isStageDropTargeted {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.white.opacity(0.05))
            }
        }
        .overlay {
            if isStageDropTargeted {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.45), lineWidth: 1.2)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isStageDropTargeted)
        .onDrop(of: [.fileURL, .image], isTargeted: $isStageDropTargeted) { providers in
            handleStageDrop(providers: providers)
        }
    }

    @ViewBuilder
    private func selectedAppHeader(_ app: LocalAppTarget) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Image(nsImage: viewModel.iconImage(for: app))
                .resizable()
                .scaledToFit()
                .frame(width: 62, height: 62)
                .shadow(color: .black.opacity(0.36), radius: 14, y: 6)
                .id(viewModel.iconRevision)

            VStack(alignment: .leading, spacing: 5) {
                Text(app.name)
                    .font(.system(size: 24, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 7) {
                    Text(app.displayPath)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.28))

                    capabilityMetadataLabel(for: app.writeCapability)
                        .fixedSize(horizontal: true, vertical: false)

                    if app.hasCustomIcon && app.writeCapability != .sipProtected {
                        Text("·")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.28))

                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(hex: "30D158"))
                                .frame(width: 5, height: 5)
                            Text(t("iconStudio.tag.customized"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.64))
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.28))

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
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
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
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(t("iconStudio.action.localCreator"))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 13)
                    .frame(height: 34)
                    .detailGlassCapsuleChrome(level: .regular)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                if app.writeCapability != .sipProtected {
                    Button {
                        viewModel.restoreDefaultIcon(for: app)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(t("iconStudio.action.restoreDefault"))
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white.opacity(app.hasCustomIcon ? 0.92 : 0.42))
                        .padding(.horizontal, 13)
                        .frame(height: 34)
                        .detailGlassCapsuleChrome(level: .regular)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!app.hasCustomIcon || viewModel.isApplyingSingle)
                    .opacity(app.hasCustomIcon && !viewModel.isApplyingSingle ? 1 : 0.48)
                }
            }
            .glassContainer(spacing: 8)
            .fixedSize(horizontal: true, vertical: false)
        }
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

        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.50))
    }

    private func aliasEditorPopover(for app: LocalAppTarget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("iconStudio.alias.popoverTitle"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
            Text(t("iconStudio.alias.popoverSubtitle"))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
            TextField(t("iconStudio.alias.placeholder"), text: $aliasDraftText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
            HStack {
                Button(t("iconStudio.alias.clear")) {
                    viewModel.saveCustomAlias("", for: app)
                    isEditingAliasPopover = false
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Button(t("save")) {
                    viewModel.saveCustomAlias(aliasDraftText, for: app)
                    isEditingAliasPopover = false
                    viewModel.fetchRemoteIconsForSelectedApp(forceRefresh: false)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .preferredColorScheme(.dark)
    }

    // MARK: - 来源分段条与风格筛选行

    private func sourceAndStyleBar(_ app: LocalAppTarget) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(IconStudioSourceTab.allCases) { tab in
                            if tab == .bundled && app.isFolder {
                                EmptyView()
                            } else {
                                let isActive = viewModel.sourceTab == tab
                                Button {
                                    viewModel.sourceTab = tab
                                    if tab == .macOSIcons && viewModel.remoteIcons.isEmpty && viewModel.remoteErrorMessage == nil {
                                        viewModel.loadContextForSelectedApp(allowRemoteFetch: viewModel.autoFetchEnabled)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: tab.systemImage)
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text(t(tab.titleKey))
                                            .font(.system(size: 12, weight: .semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(.white.opacity(isActive ? 0.96 : 0.68))
                                    .padding(.horizontal, 12)
                                    .frame(height: 30)
                                    .background {
                                        if isActive {
                                            Capsule(style: .continuous)
                                                .fill(Color.white.opacity(0.14))
                                                .overlay(
                                                    Capsule(style: .continuous)
                                                        .stroke(
                                                            LinearGradient(
                                                                colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                                                                startPoint: .topLeading,
                                                                endPoint: .bottomTrailing
                                                            ),
                                                            lineWidth: 0.7
                                                        )
                                                )
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .padding(4)
                }
                .liquidGlassSurface(.regular, in: Capsule(style: .continuous), lightweight: true)
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

                Spacer(minLength: 8)

                if viewModel.sourceTab == .macOSIcons {
                    HStack(spacing: 4) {
                        ForEach(IconStyleFilter.allCases) { style in
                            let isActive = viewModel.styleFilter == style
                            Button {
                                viewModel.updateStyleFilter(style)
                            } label: {
                                Text(t(style.titleKey))
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(isActive ? 0.96 : 0.66))
                                    .lineLimit(1)
                                    .padding(.horizontal, 11)
                                    .frame(height: 30)
                                    .background {
                                        if isActive {
                                            Capsule(style: .continuous)
                                                .fill(Color.white.opacity(0.16))
                                                .overlay(
                                                    Capsule(style: .continuous)
                                                        .stroke(
                                                            LinearGradient(
                                                                colors: [Color.white.opacity(0.30), Color.white.opacity(0.08)],
                                                                startPoint: .topLeading,
                                                                endPoint: .bottomTrailing
                                                            ),
                                                            lineWidth: 0.65
                                                        )
                                                )
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(4)
                    .liquidGlassSurface(.regular, in: Capsule(style: .continuous), lightweight: true)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

            if viewModel.sourceTab == .macOSIcons {
                HStack(spacing: 10) {
                    HStack(spacing: 9) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))

                        TextField(t("iconStudio.queryPlaceholder"), text: $viewModel.customQueryText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .onSubmit {
                                viewModel.fetchRemoteIconsForSelectedApp(
                                    customQuery: viewModel.customQueryText,
                                    forceRefresh: false
                                )
                            }

                        if viewModel.usedCacheForCurrentRemote {
                            HStack(spacing: 4) {
                                Image(systemName: "tray.full")
                                    .font(.system(size: 10.5))
                                Text(t("iconStudio.cacheHitBadge"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(.white.opacity(0.52))
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(Capsule(style: .continuous).fill(Color.white.opacity(0.08)))
                            .fixedSize(horizontal: true, vertical: false)
                        }

                        if !viewModel.customQueryText.isEmpty {
                            Button {
                                viewModel.customQueryText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .liquidGlassSurface(.regular, in: Capsule(style: .continuous), lightweight: true)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
                    )

                    HStack(spacing: 8) {
                        Button {
                            viewModel.fetchRemoteIconsForSelectedApp(
                                customQuery: viewModel.customQueryText,
                                forceRefresh: false
                            )
                        } label: {
                            Text(t("iconStudio.action.search"))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 15)
                                .frame(height: 38)
                                .detailGlassCapsuleChrome(level: .regular)
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)

                        Button {
                            viewModel.fetchRemoteIconsForSelectedApp(
                                customQuery: viewModel.customQueryText,
                                forceRefresh: true
                            )
                        } label: {
                            DetailSheetCircleIconLabel(
                                systemName: "arrow.clockwise",
                                foreground: .white.opacity(0.90),
                                fontSize: 13,
                                frameSide: 38
                            )
                            .detailGlassCircleChrome(level: .regular)
                        }
                        .buttonStyle(.plain)
                        .help(t("iconStudio.action.forceRefresh"))
                    }
                    .glassContainer(spacing: 8)
                }
            }
        }
    }

    // MARK: - 右侧内容路由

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
            IconStudioLocalCreatorView(viewModel: viewModel, selectedApp: app)
        }
    }

    @ViewBuilder
    private func macOSIconsGridContent(_ app: LocalAppTarget) -> some View {
        if viewModel.isLoadingRemote {
            Spacer()
            VStack(spacing: 10) {
                ProgressView()
                Text(t("iconStudio.loadingRemote"))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity)
            Spacer()
        } else if let errorMsg = viewModel.remoteErrorMessage {
            remoteEmptyOrErrorCard(message: errorMsg, isMissingKey: viewModel.quotaSnapshot.configuredKeyCount == 0, app: app)
        } else if viewModel.remoteIcons.isEmpty {
            if viewModel.quotaSnapshot.configuredKeyCount == 0 {
                remoteEmptyOrErrorCard(message: t("iconStudio.error.apiKeyMissing"), isMissingKey: true, app: app)
            } else {
                remoteEmptyOrErrorCard(message: t("iconStudio.empty.noRemoteResults"), isMissingKey: false, app: app)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: iconGridColumns, spacing: 16) {
                    ForEach(viewModel.remoteIcons) { candidate in
                        let key = "remote:\(candidate.id)"
                        RemoteIconCandidateCard(
                            candidate: candidate,
                            isFavorited: viewModel.isFavorite(candidate),
                            isApplying: viewModel.applyingAssetKey == key,
                            isAnyApplying: viewModel.isApplyingSingle,
                            isSipProtected: app.writeCapability == .sipProtected,
                            onApply: { viewModel.applyRemoteCandidate(candidate, to: app, assetKey: key) },
                            onToggleFavorite: { viewModel.toggleFavorite(candidate) }
                        )
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func remoteEmptyOrErrorCard(message: String, isMissingKey: Bool, app: LocalAppTarget) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                DetailSheetCircleIconLabel(
                    systemName: isMissingKey ? "key.viewfinder" : "magnifyingglass",
                    foreground: .white.opacity(0.84),
                    fontSize: 21,
                    frameSide: 56
                )
                .detailGlassCircleChrome(level: .regular)

                Text(message)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)

                HStack(spacing: 10) {
                    if isMissingKey {
                        Button(action: onOpenSettings) {
                            Text(t("iconStudio.action.configureApiKey"))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.96))
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.16))
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)

                        Link(destination: URL(string: "https://macosicons.com/zh/developers")!) {
                            Text(t("iconStudio.action.getFreeKey"))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.88))
                                .padding(.horizontal, 14)
                                .frame(height: 36)
                                .detailGlassCapsuleChrome(level: .regular)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Button {
                        viewModel.sourceTab = .bundled
                    } label: {
                        Text(t("iconStudio.action.useBundled"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .detailGlassCapsuleChrome(level: .regular)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(app.isFolder)
                    .opacity(app.isFolder ? 0.4 : 1)

                    Button {
                        viewModel.sourceTab = .localCreator
                    } label: {
                        Text(t("iconStudio.action.localCreator"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .detailGlassCapsuleChrome(level: .regular)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .glassContainer(spacing: 10)

                if !viewModel.pickSuggestions.isEmpty {
                    VStack(alignment: .center, spacing: 10) {
                        Text(t("iconStudio.suggestions.title"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(viewModel.pickSuggestions) { suggestion in
                                    Button {
                                        viewModel.customQueryText = suggestion.name
                                        if viewModel.quotaSnapshot.configuredKeyCount > 0 {
                                            viewModel.fetchRemoteIconsForSelectedApp(customQuery: suggestion.name)
                                        }
                                    } label: {
                                        HStack(spacing: 7) {
                                            if let url = suggestion.thumbnailURL {
                                                KFImage(url)
                                                    .resizable()
                                                    .scaledToFit()
                                                    .frame(width: 20, height: 20)
                                            }
                                            Text("\(suggestion.name) (\(suggestion.iconCount))")
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.86))
                                                .lineLimit(1)
                                        }
                                        .padding(.horizontal, 12)
                                        .frame(height: 32)
                                        .detailGlassCapsuleChrome(level: .regular)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 4)
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 36)
            .frame(maxWidth: .infinity)
            .liquidGlassSurface(
                .subtle,
                tint: Color.black.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous),
                lightweight: true
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.18), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.65
                    )
                    .allowsHitTesting(false)
            )
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func bundledIconsContent(_ app: LocalAppTarget) -> some View {
        if viewModel.bundledIconURLs.isEmpty {
            Spacer()
            Text(t("iconStudio.empty.noBundled"))
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity)
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: iconGridColumns, spacing: 16) {
                    ForEach(viewModel.bundledIconURLs, id: \.self) { url in
                        let key = "local:\(url.path)"
                        LocalIconTileCard(
                            image: NSImage(contentsOf: url),
                            title: url.deletingPathExtension().lastPathComponent,
                            subtitle: t("iconStudio.source.bundled"),
                            isApplying: viewModel.applyingAssetKey == key,
                            isAnyApplying: viewModel.isApplyingSingle,
                            isSipProtected: app.writeCapability == .sipProtected,
                            onApply: { viewModel.applyLocalFile(url, to: app, sourceLabel: "bundled", assetKey: key) }
                        )
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private func favoritesGridContent(_ app: LocalAppTarget) -> some View {
        if viewModel.favorites.isEmpty {
            Spacer()
            Text(t("iconStudio.empty.noFavorites"))
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity)
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: iconGridColumns, spacing: 16) {
                    ForEach(viewModel.favorites) { fav in
                        let key = "fav:\(fav.id)"
                        FavoriteTileCard(
                            favorite: fav,
                            isApplying: viewModel.applyingAssetKey == key,
                            isAnyApplying: viewModel.isApplyingSingle,
                            isSipProtected: app.writeCapability == .sipProtected,
                            onApply: { viewModel.applyFavorite(fav) },
                            onRemove: { viewModel.removeFavorite(id: fav.id) }
                        )
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private func historyGridContent(_ app: LocalAppTarget) -> some View {
        if viewModel.history.isEmpty {
            Spacer()
            Text(t("iconStudio.empty.noHistory"))
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity)
            Spacer()
        } else {
            VStack(spacing: 10) {
                HStack {
                    Spacer()
                    Button(t("iconStudio.action.clearHistory")) {
                        viewModel.clearHistory()
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .buttonStyle(.plain)
                }

                ScrollView {
                    LazyVGrid(columns: iconGridColumns, spacing: 16) {
                        ForEach(viewModel.history) { record in
                            let fileURL = IconStudioPersistenceStore.shared.historyImageURL(for: record)
                            let key = "history:\(record.id.uuidString)"
                            LocalIconTileCard(
                                image: NSImage(contentsOf: fileURL),
                                title: record.appName,
                                subtitle: record.credit.map { "by \($0)" } ?? record.sourceLabel,
                                isApplying: viewModel.applyingAssetKey == key,
                                isAnyApplying: viewModel.isApplyingSingle,
                                isSipProtected: app.writeCapability == .sipProtected,
                                onApply: { viewModel.applyHistoryRecord(record) }
                            )
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    // MARK: - 底部 Toast（与详情页一致）

    private func statusToastBanner(message: String, isError: Bool, isBusy: Bool) -> some View {
        HStack(spacing: 10) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(isError ? Color(hex: "FF9F43") : Color(hex: "30D158"))
            }
            Text(message)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))

            if viewModel.statusBannerNeedsAppManagement && isError && !isBusy {
                Button(t("iconStudio.permission.openSettingsButton")) {
                    viewModel.openAppManagementSettings()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.96))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule(style: .continuous).fill(Color(hex: "FF9F43").opacity(0.28)))
                .buttonStyle(.plain)
            }

            if viewModel.canUndoLastApply && !isError && !isBusy {
                Button(t("iconStudio.action.undo")) {
                    viewModel.undoLastApply()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule(style: .continuous).fill(Color.white.opacity(0.14)))
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .detailGlassCapsuleChrome(tint: Color.black.opacity(0.42), level: .max)
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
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
        if q.configuredKeyCount == 0 || q.remaining == 0 {
            return Color(hex: "FF9F43")
        }
        return Color(hex: "30D158")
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

// MARK: - 独立观察 ArcBackgroundSettings 的氛围背景

private struct IconStudioAtmosphereBackground: View {
    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared

    private static let studioTint = ExploreAtmosphereTint(
        primary: Color(hex: "3C4659"),
        secondary: Color(hex: "252B37"),
        tertiary: Color(hex: "4A566B"),
        baseTop: Color(hex: "14161B"),
        baseBottom: Color(hex: "0B0C10")
    )

    var body: some View {
        ArcAtmosphereBackground(
            tint: Self.studioTint,
            referenceImage: nil,
            isLightMode: false,
            dotGridOpacity: arcSettings.dotGridOpacity,
            useNoise: arcSettings.useNoiseTexture,
            grainIntensity: arcSettings.grainIntensity,
            lightweight: true
        )
    }
}

// MARK: - 左侧应用列表行（单色调原生玻璃选态）

private struct LocalAppRowView: View {
    let app: LocalAppTarget
    let icon: NSImage
    let iconRevision: UUID
    let alias: String?
    let isSelected: Bool
    let isMultiSelectMode: Bool
    let isChecked: Bool
    let onTap: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                if isMultiSelectMode {
                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(isChecked ? 0.96 : 0.35))
                        .opacity(app.writeCapability == .sipProtected ? 0.3 : 1)
                }

                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 32, height: 32)
                    .id(iconRevision)

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.white.opacity(isSelected ? 0.96 : 0.86))
                        .lineLimit(1)

                    if let alias, alias.caseInsensitiveCompare(app.name) != .orderedSame {
                        Text(alias)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.58))
                            .lineLimit(1)
                    } else {
                        Text(app.isFolder ? t("iconStudio.tag.folder") : (app.bundleVersion ?? "/Applications"))
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.46))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if app.writeCapability == .sipProtected {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.32))
                        .help(t("iconStudio.badge.sipProtected"))
                } else if app.hasCustomIcon {
                    Circle()
                        .fill(Color(hex: "30D158").opacity(0.9))
                        .frame(width: 6, height: 6)
                        .help(t("iconStudio.tag.customized"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(isSelected ? 0.13 : (isHovered ? 0.06 : 0)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isSelected ? 0.24 : 0),
                                Color.white.opacity(isSelected ? 0.06 : 0),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.65
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 共享图标陈列玻璃卡片壳

private struct IconGalleryCardShell<IconContent: View, TopRightBadge: View, HoverActions: View>: View {
    let title: String
    let subtitle: String
    var forceShowActions: Bool = false
    @Binding var isHovered: Bool
    @ViewBuilder let iconContent: () -> IconContent
    @ViewBuilder let topRightBadge: () -> TopRightBadge
    @ViewBuilder let hoverActions: () -> HoverActions

    private var showsActions: Bool {
        isHovered || forceShowActions
    }

    var body: some View {
        VStack(spacing: 10) {
            iconContent()
                .frame(width: 86, height: 86)
                .shadow(color: .black.opacity(0.30), radius: 10, y: 5)
                .scaleEffect(showsActions ? 1.04 : 1.0)
                .animation(AppFluidMotion.hoverEase, value: showsActions)
                .frame(maxWidth: .infinity)
                .padding(.top, 14)

            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.44))
                    .lineLimit(1)
            }
            .opacity(showsActions ? 0 : 1)
            .padding(.bottom, 12)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .liquidGlassSurface(
            .subtle,
            tint: Color.white.opacity(showsActions ? 0.055 : 0.018),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            lightweight: true
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(showsActions ? 0.30 : 0.14),
                            Color.white.opacity(showsActions ? 0.08 : 0.03),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        )
        .overlay(alignment: .topTrailing) {
            topRightBadge()
                .padding(10)
        }
        .overlay(alignment: .bottom) {
            if showsActions {
                hoverActions()
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onHover { hovering in
            withAnimation(AppFluidMotion.hoverEase) {
                isHovered = hovering
            }
        }
    }
}

private struct IconCardApplyPillButton: View {
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let onApply: () -> Void

    var body: some View {
        Button(action: onApply) {
            HStack(spacing: 5) {
                if isApplying {
                    ProgressView()
                        .controlSize(.small)
                } else if isSipProtected {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(isApplying ? t("iconStudio.action.applying") : t("iconStudio.action.apply"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white.opacity(0.96))
            .padding(.horizontal, 13)
            .frame(height: 28)
            .contentShape(Capsule(style: .continuous))
            .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.18))
        }
        .buttonStyle(.plain)
        .disabled(isAnyApplying)
        .opacity((isAnyApplying && !isApplying) ? 0.45 : (isSipProtected ? 0.65 : 1))
        .help(isSipProtected ? t("iconStudio.badge.sipProtected") : t("iconStudio.action.apply"))
    }
}

private struct RemoteIconCandidateCard: View {
    let candidate: MacOSIconCandidate
    let isFavorited: Bool
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let onApply: () -> Void
    let onToggleFavorite: () -> Void

    @State private var isHovered = false

    var body: some View {
        IconGalleryCardShell(
            title: candidate.credit ?? candidate.appName,
            subtitle: "↓ \(candidate.formattedDownloads)",
            forceShowActions: isApplying,
            isHovered: $isHovered
        ) {
            KFImage(candidate.lowResPngURL)
                .placeholder {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                        .overlay { ProgressView().controlSize(.small) }
                }
                .resizable()
                .scaledToFit()
        } topRightBadge: {
            if candidate.isLiquidGlass {
                DetailSheetCircleIconLabel(
                    systemName: "sparkles",
                    foreground: .white.opacity(0.72),
                    fontSize: 9.5,
                    frameSide: 22
                )
                .detailGlassCircleChrome(level: .subtle)
                .help("Liquid Glass")
            }
        } hoverActions: {
            HStack(spacing: 6) {
                IconCardApplyPillButton(
                    isApplying: isApplying,
                    isAnyApplying: isAnyApplying,
                    isSipProtected: isSipProtected,
                    onApply: onApply
                )

                Button(action: onToggleFavorite) {
                    DetailSheetCircleIconLabel(
                        systemName: isFavorited ? "heart.fill" : "heart",
                        foreground: isFavorited ? Color(hex: "FF5A7D") : .white.opacity(0.92),
                        fontSize: 11,
                        frameSide: 28
                    )
                    .contentShape(Circle())
                    .detailGlassCircleChrome(level: .regular)
                }
                .buttonStyle(.plain)
            }
            .glassContainer(spacing: 6)
        }
    }
}

private struct LocalIconTileCard: View {
    let image: NSImage?
    let title: String
    let subtitle: String
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let onApply: () -> Void

    @State private var isHovered = false

    var body: some View {
        IconGalleryCardShell(
            title: title,
            subtitle: subtitle,
            forceShowActions: isApplying,
            isHovered: $isHovered
        ) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.4))
            }
        } topRightBadge: {
            EmptyView()
        } hoverActions: {
            IconCardApplyPillButton(
                isApplying: isApplying,
                isAnyApplying: isAnyApplying,
                isSipProtected: isSipProtected,
                onApply: onApply
            )
        }
    }
}

private struct FavoriteTileCard: View {
    let favorite: FavoriteIconRecord
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let onApply: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        IconGalleryCardShell(
            title: favorite.appName,
            subtitle: favorite.credit.map { "by \($0)" } ?? t("iconStudio.source.favorites"),
            forceShowActions: isApplying,
            isHovered: $isHovered
        ) {
            if let url = favorite.lowResPngURL {
                KFImage(url)
                    .resizable()
                    .scaledToFit()
            } else if let localURL = IconStudioPersistenceStore.shared.favoriteLocalFileURL(for: favorite),
                      let img = NSImage(contentsOf: localURL) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "heart")
                    .font(.system(size: 28))
                    .foregroundStyle(.white.opacity(0.45))
            }
        } topRightBadge: {
            EmptyView()
        } hoverActions: {
            HStack(spacing: 6) {
                IconCardApplyPillButton(
                    isApplying: isApplying,
                    isAnyApplying: isAnyApplying,
                    isSipProtected: isSipProtected,
                    onApply: onApply
                )

                Button(action: onRemove) {
                    DetailSheetCircleIconLabel(
                        systemName: "trash",
                        foreground: .white.opacity(0.92),
                        fontSize: 10.5,
                        frameSide: 28
                    )
                    .contentShape(Circle())
                    .detailGlassCircleChrome(level: .regular)
                }
                .buttonStyle(.plain)
            }
            .glassContainer(spacing: 6)
        }
    }
}
