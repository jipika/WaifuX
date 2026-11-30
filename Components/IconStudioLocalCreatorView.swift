import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 本地图片 Squircle 制标工坊（零 API 消耗）

struct IconStudioLocalCreatorView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    let selectedApp: LocalAppTarget?

    @State private var isDragTargeted = false
    @State private var selectedPresetColor: String = "1F2937"

    private let colorSwatches = ["1F2937", "0F172A", "311042", "3B0D1D", "0B3B3C", "F5F5F7"]

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 24) {
                previewColumn
                controlsColumn
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 4)
        }
    }

    // MARK: - 左侧预览与拖放区

    private var previewColumn: some View {
        VStack(spacing: 14) {
            ZStack {
                if let preview = viewModel.creatorPreviewImage ?? viewModel.creatorSourceImage {
                    VStack(spacing: 10) {
                        Image(nsImage: preview)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 176, height: 176)
                            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)

                        Text(t("iconStudio.creator.dropReplace"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))
                    }
                    .padding(18)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.badge.plus")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.white.opacity(0.65))
                        Text(t("iconStudio.creator.dropHint"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.86))
                        Text(t("iconStudio.creator.formats"))
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .padding(24)
                }
            }
            .frame(width: 248, height: 248)
            .liquidGlassSurface(
                .subtle,
                tint: Color.black.opacity(isDragTargeted ? 0.24 : 0.14),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous),
                lightweight: true
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(isDragTargeted ? 0.65 : 0.16),
                        style: StrokeStyle(
                            lineWidth: isDragTargeted ? 1.5 : 0.8,
                            dash: viewModel.creatorSourceImage == nil ? [6, 5] : []
                        )
                    )
                    .allowsHitTesting(false)
            )
            .onDrop(of: [.fileURL, .image], isTargeted: $isDragTargeted) { providers in
                handleDrop(providers: providers)
            }

            Button {
                viewModel.openCreatorWithFilePicker()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(t("iconStudio.creator.chooseFile"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 248, height: 36)
                .detailGlassCapsuleChrome(level: .regular)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 右侧参数与操作

    private var controlsColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("iconStudio.creator.title"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))

                Text(t("iconStudio.creator.subtitle"))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
            }

            VStack(spacing: 12) {
                sliderRow(
                    title: t("iconStudio.creator.scale"),
                    valueText: String(format: "%.0f%%", viewModel.creatorSettings.scale * 100),
                    value: Binding(
                        get: { viewModel.creatorSettings.scale },
                        set: {
                            viewModel.creatorSettings.scale = $0
                            viewModel.rebuildCreatorPreview()
                        }
                    ),
                    range: 0.55...1.60
                )

                sliderRow(
                    title: t("iconStudio.creator.padding"),
                    valueText: String(format: "%.0f%%", viewModel.creatorSettings.paddingRatio * 100),
                    value: Binding(
                        get: { viewModel.creatorSettings.paddingRatio },
                        set: {
                            viewModel.creatorSettings.paddingRatio = $0
                            viewModel.rebuildCreatorPreview()
                        }
                    ),
                    range: 0.0...0.18
                )
            }
            .padding(14)
            .liquidGlassSurface(
                .subtle,
                tint: Color.black.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                lightweight: true
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.16), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.65
                    )
                    .allowsHitTesting(false)
            )

            // 蒙版与光影开关
            VStack(spacing: 10) {
                toggleRow(title: t("iconStudio.creator.squircleMask"), isOn: Binding(
                    get: { viewModel.creatorSettings.applySquircleMask },
                    set: {
                        viewModel.creatorSettings.applySquircleMask = $0
                        viewModel.rebuildCreatorPreview()
                    }
                ))
                toggleRow(title: t("iconStudio.creator.glassRim"), isOn: Binding(
                    get: { viewModel.creatorSettings.liquidGlassRim },
                    set: {
                        viewModel.creatorSettings.liquidGlassRim = $0
                        viewModel.rebuildCreatorPreview()
                    }
                ))
                toggleRow(title: t("iconStudio.creator.dropShadow"), isOn: Binding(
                    get: { viewModel.creatorSettings.dropShadow },
                    set: {
                        viewModel.creatorSettings.dropShadow = $0
                        viewModel.rebuildCreatorPreview()
                    }
                ))
            }
            .padding(14)
            .liquidGlassSurface(
                .subtle,
                tint: Color.black.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                lightweight: true
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.16), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.65
                    )
                    .allowsHitTesting(false)
            )

            // 底色模式
            VStack(alignment: .leading, spacing: 8) {
                Text(t("iconStudio.creator.background"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        bgChip(title: t("iconStudio.creator.bgTransparent"), isActive: viewModel.creatorSettings.backgroundMode == .transparent) {
                            viewModel.creatorSettings.backgroundMode = .transparent
                            viewModel.rebuildCreatorPreview()
                        }
                        bgChip(title: t("iconStudio.creator.bgAutoDominant"), isActive: viewModel.creatorSettings.backgroundMode == .autoDominant) {
                            viewModel.creatorSettings.backgroundMode = .autoDominant
                            viewModel.rebuildCreatorPreview()
                        }
                        bgChip(title: t("iconStudio.creator.bgDarkGlass"), isActive: viewModel.creatorSettings.backgroundMode == .darkGlass) {
                            viewModel.creatorSettings.backgroundMode = .darkGlass
                            viewModel.rebuildCreatorPreview()
                        }

                        ForEach(colorSwatches, id: \.self) { hex in
                            Button {
                                selectedPresetColor = hex
                                viewModel.creatorSettings.backgroundMode = .customHex(hex)
                                viewModel.rebuildCreatorPreview()
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 20, height: 20)
                                    .overlay(
                                        Circle()
                                            .stroke(
                                                viewModel.creatorSettings.backgroundMode == .customHex(hex)
                                                    ? Color.white
                                                    : Color.white.opacity(0.25),
                                                lineWidth: viewModel.creatorSettings.backgroundMode == .customHex(hex) ? 1.8 : 0.7
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // 应用按钮组
            HStack(spacing: 10) {
                Button {
                    viewModel.applyComposedCreatorIconToSelectedApp()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(
                            selectedApp.map { String(format: t("iconStudio.creator.applyTo"), $0.name) }
                                ?? t("iconStudio.creator.selectAppFirst")
                        )
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.96))
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.16))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(selectedApp == nil || viewModel.creatorSourceImage == nil || viewModel.isApplyingSingle || selectedApp?.writeCapability == .sipProtected)
                .opacity((selectedApp == nil || viewModel.creatorSourceImage == nil || selectedApp?.writeCapability == .sipProtected) ? 0.45 : 1)

                Button {
                    viewModel.saveComposedCreatorIconToFavorites()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "heart")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(t("iconStudio.creator.saveFavorite"))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.90))
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .detailGlassCapsuleChrome(level: .regular)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(viewModel.creatorSourceImage == nil)
                .opacity(viewModel.creatorSourceImage == nil ? 0.45 : 1)
            }
            .glassContainer(spacing: 10)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 82, alignment: .leading)
            Slider(value: value, in: range)
                .tint(.white.opacity(0.85))
            Text(valueText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func toggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
            Spacer()
            MacToggle(isOn: isOn)
        }
    }

    private func bgChip(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isActive ? 0.96 : 0.66))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(isActive ? 0.18 : 0.05))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(isActive ? 0.45 : 0.10), lineWidth: 0.65)
                )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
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
                            viewModel.loadCreatorImage(from: url, openTab: false)
                        }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    if let data, let image = NSImage(data: data) {
                        Task { @MainActor in
                            viewModel.loadCreatorImage(image, openTab: false)
                        }
                    }
                }
                return true
            }
        }
        return false
    }
}
