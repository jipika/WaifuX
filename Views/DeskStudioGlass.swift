import SwiftUI
import AppKit

// MARK: - 桌搭工坊液态玻璃表面
//
// macOS 26+ 使用原生 Liquid Glass API（glassEffect / GlassEffectContainer），
// macOS 14/15 回退到系统材质 .ultraThinMaterial + 细描边，保持同一套玻璃语言。
// 这是与系统播放器控件、Dock 胶囊同一代材质：圆角胶囊、轻微着色提亮、玻璃边缘高光。

struct DeskGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    var shape: S
    var tint: Color = Color.white.opacity(0.06)
    var interactive: Bool = false
    var strokeOpacity: Double = 0.14

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let glass: Glass = interactive
                ? Glass.regular.tint(tint).interactive()
                : Glass.regular.tint(tint)
            content
                .glassEffect(glass, in: shape)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(strokeOpacity + 0.10),
                                Color.white.opacity(strokeOpacity * 0.5),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.7
                    )
                }
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(tint, in: shape)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(strokeOpacity + 0.06),
                                Color.white.opacity(strokeOpacity * 0.5),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.7
                    )
                }
                .shadow(color: Color.black.opacity(0.28), radius: 14, x: 0, y: 6)
        }
    }
}

extension View {
    /// 液态玻璃表面：macOS 26+ 原生 `glassEffect`，旧系统 `.ultraThinMaterial` 回退。
    func deskGlassSurface<S: InsettableShape>(
        in shape: S = Capsule(style: .continuous),
        tint: Color = Color.white.opacity(0.06),
        interactive: Bool = false,
        strokeOpacity: Double = 0.14
    ) -> some View {
        modifier(DeskGlassSurfaceModifier(shape: shape, tint: tint, interactive: interactive, strokeOpacity: strokeOpacity))
    }

    /// 把相邻的玻璃控件包进同一个 GlassEffectContainer（macOS 26+），让它们能彼此采样融合。
    @ViewBuilder
    func deskGlassGroup(spacing: CGFloat = 8) -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
    }
}

// MARK: - 玻璃胶囊按钮（顶部栏、坞内工具）

struct DeskGlassIconButton: View {
    let systemName: String
    var help: String = ""
    var size: CGFloat = 34
    var isActive: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.92))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .deskGlassSurface(
            in: Circle(),
            tint: isActive ? Color.accentColor.opacity(0.35) : Color.white.opacity(isHovered ? 0.12 : 0.05),
            interactive: true,
            strokeOpacity: isHovered ? 0.24 : 0.12
        )
        .scaleEffect(isHovered ? 1.04 : 1.0)
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: isHovered)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

/// 顶部栏右侧的图文玻璃胶囊按钮（导入桌面照片）。
struct DeskGlassLabelButton: View {
    let systemName: String
    let title: String
    var help: String = ""
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemName)
                    .font(.system(size: 13, weight: .medium))
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(Color.white.opacity(0.94))
            .padding(.horizontal, 13)
            .frame(height: 34)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .deskGlassSurface(
            in: Capsule(style: .continuous),
            tint: Color.white.opacity(isHovered ? 0.12 : 0.05),
            interactive: true,
            strokeOpacity: isHovered ? 0.22 : 0.12
        )
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: isHovered)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - 主 CTA / 次按钮：系统胶囊（macOS 26+ glassProminent / glass，旧系统 borderedProminent / bordered）
//
// 主次两枚都走系统按钮样式，并共用同一控制尺寸与同样的 label 内容高度（DeskDockActionHeight.content），
// 由系统负责内部留白，这样视觉高度只由 controlSize 决定，不会因为一个手写 frame(height:)、
// 一个系统样式而一高一矮。

enum DeskDockActionMetrics {
    /// 主/次按钮 label 内容的统一高度；系统样式在此基础上加相同的上下留白。
    static let contentHeight: CGFloat = 22
}

struct DeskPrimaryCapsuleButton: View {
    let title: String
    var symbolName: String = "arrow.up.right"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: symbolName)
                    .font(.system(size: 12, weight: .bold))
            }
            .frame(height: DeskDockActionMetrics.contentHeight)
            .padding(.horizontal, 8)
        }
        .modifier(DeskPrimaryProminentStyle())
    }
}

/// 次按钮（如坞内「调整构图」）：与主 CTA 同尺寸的系统玻璃胶囊，视觉分量低一档。
struct DeskSecondaryCapsuleButton: View {
    let title: String
    var systemName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemName)
                    .font(.system(size: 13, weight: .medium))
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)
            }
            .frame(height: DeskDockActionMetrics.contentHeight)
            .padding(.horizontal, 12)
        }
        .modifier(DeskSecondaryGlassStyle())
    }
}

/// 主 CTA 交给系统渲染：系统高亮色（accent）+ prominent 玻璃，按压/聚焦/无障碍外观与仓库内
/// RendererComponentUpdateView 的主操作按钮一致；macOS 14/15 回退 borderedProminent。
private struct DeskPrimaryProminentStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(.accentColor)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(.accentColor)
        }
    }
}

/// 次按钮使用的系统玻璃样式：controlSize 与主 CTA 保持一致。
private struct DeskSecondaryGlassStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        }
    }
}

// MARK: - 玻璃滑块（构图面板）

struct DeskGlassSlider: View {
    let title: String
    let valueText: String
    let range: ClosedRange<Double>
    @Binding var value: Double
    var defaultValue: Double = 0
    var onEditingEnded: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.86))
                Spacer(minLength: 8)
                Text(valueText)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.94))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.10), in: Capsule())
                Button {
                    value = defaultValue
                    onEditingEnded?()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(t("desk.action.reset"))
            }
            Slider(value: $value, in: range)
                .controlSize(.small)
                .tint(Color(red: 0.62, green: 0.82, blue: 1.0))
                .onChange(of: value) { _, _ in
                    onEditingEnded?()
                }
        }
    }
}

// MARK: - 玻璃分段控件（顶栏景别切换、坞内产品切换）

struct DeskGlassSegment<Item: Hashable>: View {
    let item: Item
    let isSelected: Bool
    let title: String
    var systemName: String? = nil
    var thumbnailName: String? = nil
    /// 动态缩略图（键帽：随当前画作更新的空格键印图）；有值时覆盖 thumbnailName。
    var thumbnailImage: NSImage? = nil
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let thumbnailImage {
                    Image(nsImage: thumbnailImage)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 34, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                } else if let thumbnailName {
                    DeskAssetImage(name: thumbnailName, fallbackSymbol: "photo")
                        .frame(width: 34, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                }
                if let systemName {
                    Image(systemName: systemName)
                        .font(.system(size: 12, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.78))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.20))
                        .overlay {
                            Capsule(style: .continuous)
                                .strokeBorder(Color.white.opacity(0.30), lineWidth: 0.8)
                        }
                        .shadow(color: Color.black.opacity(0.18), radius: 4, x: 0, y: 2)
                } else if isHovered {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.08))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.30, dampingFraction: 0.80), value: isSelected)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 从 Bundle/源码资源目录加载图片（仅界面用，合成走 CGImage）

struct DeskAssetImage: View {
    let name: String
    var fallbackSymbol: String = "photo"
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: fallbackSymbol)
                    .resizable()
                    .scaledToFit()
                    .padding(4)
                    .foregroundStyle(Color.white.opacity(0.6))
            }
        }
        .task(id: name) {
            if image == nil {
                if let url = DeskStudioAssets.url(forResource: name) {
                    image = NSImage(contentsOf: url)
                }
            }
        }
    }
}
