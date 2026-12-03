import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 本地图片 Squircle 制标工坊（暗色液态玻璃风格，零 API 消耗）

struct IconStudioLocalCreatorView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    let selectedApp: LocalAppTarget?

    @Environment(\.explorePageAtmosphereTint) private var atmosphereTint
    @State private var isDragTargeted = false
    @State private var selectedPresetColor: String = "1F2937"

    private let colorSwatches = ["1F2937", "0F172A", "311042", "3B0D1D", "0B3B3C", "F5F5F7"]
    private let txt = ArcTextColors(isLightMode: false)
    private var accentTint: Color { atmosphereTint.primary }

    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            previewColumn
            controlsColumn
        }
    }

    // MARK: - 左侧预览与拖放区

    private var previewColumn: some View {
        VStack(spacing: 12) {
            ZStack {
                if let preview = viewModel.creatorPreviewImage ?? viewModel.creatorSourceImage {
                    VStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(accentTint.opacity(0.20))
                                .frame(width: 144, height: 144)
                                .blur(radius: 26)

                            Image(nsImage: preview)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 170, height: 170)
                                .shadow(color: Color.black.opacity(0.36), radius: 14, y: 6)
                        }

                        Text(t("iconStudio.creator.dropReplace"))
                            .font(.caption)
                            .foregroundStyle(txt.secondary)
                    }
                    .padding(18)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.badge.plus")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(accentTint)
                        Text(t("iconStudio.creator.dropHint"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(txt.primary)
                            .multilineTextAlignment(.center)
                        Text(t("iconStudio.creator.formats"))
                            .font(.caption)
                            .foregroundStyle(txt.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                }
            }
            .frame(width: 244, height: 244)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(isDragTargeted ? accentTint.opacity(0.14) : Color.black.opacity(0.34))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        isDragTargeted ? accentTint.opacity(0.8) : Color.white.opacity(0.12),
                        style: StrokeStyle(
                            lineWidth: isDragTargeted ? 1.8 : 1,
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
                Label(t("iconStudio.creator.chooseFile"), systemImage: "folder")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(txt.primary.opacity(0.92))
                    .frame(width: 244, height: 34)
                    .iconStudioDarkControlCapsule(fillOpacity: 0.56)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 右侧参数与操作

    private var controlsColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(t("iconStudio.creator.title"))
                    .font(.headline)
                    .foregroundStyle(txt.primary)

                Text(t("iconStudio.creator.subtitle"))
                    .font(.callout)
                    .foregroundStyle(txt.secondary)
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
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.28))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
                    .allowsHitTesting(false)
            )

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
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.28))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
                    .allowsHitTesting(false)
            )

            // 底色模式
            VStack(alignment: .leading, spacing: 8) {
                Text(t("iconStudio.creator.background"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(txt.primary)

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
                            let isChosen = viewModel.creatorSettings.backgroundMode == .customHex(hex)
                            Button {
                                selectedPresetColor = hex
                                viewModel.creatorSettings.backgroundMode = .customHex(hex)
                                viewModel.rebuildCreatorPreview()
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 22, height: 22)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(
                                                isChosen ? accentTint : Color.white.opacity(0.18),
                                                lineWidth: isChosen ? 2.2 : 1
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 应用按钮组
            HStack(spacing: 10) {
                let applyDisabled = selectedApp == nil || viewModel.creatorSourceImage == nil || viewModel.isApplyingSingle || selectedApp?.writeCapability == .sipProtected
                Button {
                    viewModel.applyComposedCreatorIconToSelectedApp()
                } label: {
                    Label(
                        selectedApp.map { String(format: t("iconStudio.creator.applyTo"), $0.name) }
                            ?? t("iconStudio.creator.selectAppFirst"),
                        systemImage: "checkmark.circle"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .iconStudioAccentSurface(tint: accentTint)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(applyDisabled)
                .opacity(applyDisabled ? 0.45 : 1)

                Button {
                    viewModel.saveComposedCreatorIconToFavorites()
                } label: {
                    Label(t("iconStudio.creator.saveFavorite"), systemImage: "heart")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.56)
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
                .font(.callout)
                .foregroundStyle(txt.primary)
                .frame(width: 82, alignment: .leading)
            Slider(value: value, in: range)
                .tint(IconStudioAdaptivePalette(tint: accentTint).accentBorder)
            Text(valueText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(txt.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func toggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.callout)
                .foregroundStyle(txt.primary)
            Spacer()
            MacToggle(isOn: isOn)
        }
    }

    private func bgChip(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? Color.white : txt.secondary)
                .lineLimit(1)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background {
                    if isActive {
                        IconStudioAccentCapsulePill(tint: accentTint)
                    } else {
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.07))
                            .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6))
                    }
                }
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
