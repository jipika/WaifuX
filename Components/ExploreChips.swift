import SwiftUI

// MARK: - 通用分类芯片

public struct CategoryChip: View {
    let icon: String
    let title: String
    let accentColors: [String]
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    @State private var isHovered = false

    public init(
        icon: String,
        title: String,
        accentColors: [String],
        isSelected: Bool,
        action: @escaping () -> Void
    ) {
        self.icon = icon
        self.title = title
        self.accentColors = accentColors
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: accentColors.map(Color.init(hex:)),
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 22, height: 22)

                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(isSelected ? .white : .black.opacity(0.78))
                }

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(txt.primary.opacity(isSelected ? 0.96 : 0.84))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                ZStack {
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                    if let accentColor = accentColors.first {
                        Capsule(style: .continuous)
                            .fill(Color(hex: accentColor).opacity(isSelected ? (isLightMode ? 0.18 : 0.15) : (isLightMode ? 0.08 : 0.08)))
                    }
                }
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(
                        (accentColors.first.map { Color(hex: $0) } ?? (isLightMode ? Color.black : Color.white))
                            .opacity(isSelected ? (isLightMode ? 0.45 : 0.35) : (isLightMode ? 0.22 : 0.15)),
                        lineWidth: 0.6
                    )
            )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered && !isSelected ? 1.02 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .throttledHover(interval: 0.05) { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Pixiv 作品类型分类芯片

public struct PixivWorkTypeChip: View {
    let workType: PixivWorkType
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    @State private var isHovered = false

    public init(
        workType: PixivWorkType,
        isSelected: Bool,
        action: @escaping () -> Void
    ) {
        self.workType = workType
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: workType.accentColors.map(Color.init(hex:)),
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 22, height: 22)

                    Image(systemName: workType.icon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(isSelected ? .white : .black.opacity(0.78))
                }

                Text(workType.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(txt.primary.opacity(isSelected ? 0.96 : 0.84))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                ZStack {
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                    if let accentColor = workType.accentColors.first {
                        Capsule(style: .continuous)
                            .fill(Color(hex: accentColor).opacity(isSelected ? (isLightMode ? 0.18 : 0.15) : 0.08))
                    }
                }
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(
                        (workType.accentColors.first.map { Color(hex: $0) } ?? (isLightMode ? Color.black : Color.white))
                            .opacity(isSelected ? (isLightMode ? 0.45 : 0.35) : (isLightMode ? 0.22 : 0.15)),
                        lineWidth: 0.6
                    )
            )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered && !isSelected ? 1.02 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .throttledHover(interval: 0.05) { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 通用标签芯片

public struct TagChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    @State private var isHovered = false

    public init(title: String, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(txt.primary.opacity(isSelected ? 0.95 : 0.78))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(txt.primary.opacity(isSelected ? 0.3 : 0.15), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .throttledHover(interval: 0.05) { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 探索页搜索栏

public struct ExploreSearchBar<TrailingSlot: View>: View {
    @Binding var text: String
    let placeholder: String
    let tint: Color
    let onSubmit: () -> Void
    let onClear: () -> Void
    var translatedText: String? = nil
    var isTranslating: Bool = false
    var onDismissTranslation: (() -> Void)? = nil
    private let showsTrailingSlot: Bool
    private let trailingSlot: TrailingSlot

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }

    public init(
        text: Binding<String>,
        placeholder: String,
        tint: Color,
        onSubmit: @escaping () -> Void,
        onClear: @escaping () -> Void,
        translatedText: String? = nil,
        isTranslating: Bool = false,
        onDismissTranslation: (() -> Void)? = nil,
        showsTrailingSlot: Bool = true,
        @ViewBuilder trailingSlot: () -> TrailingSlot
    ) {
        self._text = text
        self.placeholder = placeholder
        self.tint = tint
        self.onSubmit = onSubmit
        self.onClear = onClear
        self.translatedText = translatedText
        self.isTranslating = isTranslating
        self.onDismissTranslation = onDismissTranslation
        self.showsTrailingSlot = showsTrailingSlot
        self.trailingSlot = trailingSlot()
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(txt.secondary.opacity(0.75))

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(txt.primary.opacity(0.92))
                .onSubmit(onSubmit)

            if let translated = translatedText, !translated.isEmpty {
                translationTag(text: translated)
                    .fixedSize()
                    .transition(.scale.combined(with: .opacity))
            } else if isTranslating {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 16, height: 16)
            }

            if !text.isEmpty {
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(txt.secondary.opacity(0.5))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }

            if showsTrailingSlot {
                HStack(spacing: 6) {
                    Rectangle()
                        .fill(txt.primary.opacity(0.14))
                        .frame(width: 1, height: 18)

                    trailingSlot
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, showsTrailingSlot ? 6 : 16)
        .frame(maxWidth: 460)
        .frame(height: 46)
        .exploreFrostedCapsule(
            tint: tint,
            material: .ultraThinMaterial,
            tintLayerOpacity: 0.06
        )
    }

    private func translationTag(text: String) -> some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.tail)

            if let onDismiss = onDismissTranslation {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(tint.opacity(0.7))
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(0.12))
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(tint.opacity(0.25), lineWidth: 0.5)
        )
    }
}

public extension ExploreSearchBar where TrailingSlot == EmptyView {
    init(
        text: Binding<String>,
        placeholder: String,
        tint: Color,
        onSubmit: @escaping () -> Void,
        onClear: @escaping () -> Void,
        translatedText: String? = nil,
        isTranslating: Bool = false,
        onDismissTranslation: (() -> Void)? = nil
    ) {
        self.init(
            text: text,
            placeholder: placeholder,
            tint: tint,
            onSubmit: onSubmit,
            onClear: onClear,
            translatedText: translatedText,
            isTranslating: isTranslating,
            onDismissTranslation: onDismissTranslation,
            showsTrailingSlot: false
        ) {
            EmptyView()
        }
    }
}

// MARK: - 重置按钮

public struct ResetFiltersButton: View {
    let tint: Color
    let action: () -> Void

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    @State private var isHovered = false

    public init(tint: Color, action: @escaping () -> Void) {
        self.tint = tint
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(txt.primary.opacity(0.92))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .arcFrostedCircle(
                    intensity: ArcBackgroundSettings.shared.frostedIntensity,
                    isLightMode: isLightMode,
                    accentColor: tint
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.05 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 随机氛围背景按钮
public struct RandomAtmosphereButton: View {
    let tint: Color
    let action: () -> Void

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    @State private var isHovered = false

    public init(tint: Color, action: @escaping () -> Void) {
        self.tint = tint
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(txt.primary.opacity(0.92))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .exploreFrostedCircle(tint: tint)
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.05 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 排序菜单

public struct SortMenu<SortOption: SortOptionProtocol>: View {
    let options: [SortOption]
    @Binding var selected: SortOption
    let tint: Color

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }

    public init(options: [SortOption], selected: Binding<SortOption>, tint: Color) {
        self.options = options
        self._selected = selected
        self.tint = tint
    }

    public var body: some View {
        Menu {
            ForEach(options) { option in
                Button(option.menuTitle) {
                    selected = option
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                Text(selected.title)
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(txt.primary.opacity(0.92))
            .padding(.horizontal, 16)
            .frame(height: 38)
            .arcFrostedCapsule(
                intensity: ArcBackgroundSettings.shared.frostedIntensity,
                isLightMode: isLightMode,
                accentColor: tint
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

// MARK: - Filter Chip

public struct FilterChip: View {
    public let title: String
    public let subtitle: String
    public let isSelected: Bool
    public let tint: Color
    public let action: () -> Void
    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    @State private var isHovered = false

    public init(title: String, subtitle: String = "", isSelected: Bool, tint: Color, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.tint = tint
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(txt.primary.opacity(0.94))
                // if !subtitle.isEmpty {
                //     Text(subtitle).font(.system(size: 11, weight: .medium)).foregroundStyle(txt.secondary.opacity(0.8))
                // }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .arcFrostedGlass(
                cornerRadius: 16,
                intensity: ArcBackgroundSettings.shared.frostedIntensity,
                isLightMode: isLightMode,
                accentColor: tint,
                useNoise: false // 按钮不显示颗粒效果
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(tint.opacity(0.65), lineWidth: 1)
                        }
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 排序选项协议

public protocol SortOptionProtocol: Identifiable, Hashable {
    var title: String { get }
    var menuTitle: String { get }
}

// MARK: - 探索页统一毛玻璃（系统 Material，不使用 Liquid Glass）

public extension View {
    /// 胶囊控件：源标签、排序菜单、比例菜单等
    func exploreFrostedCapsule(
        tint: Color,
        material: Material = .thinMaterial,
        tintLayerOpacity: Double = 0.04
    ) -> some View {
        background {
            ZStack {
                Capsule(style: .continuous)
                    .fill(material)
                Capsule(style: .continuous)
                    .fill(tint.opacity(tintLayerOpacity))
            }
        }
        .overlay(
            Capsule(style: .continuous)
                .stroke(ArcBackgroundSettings.shared.isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.18), lineWidth: 0.5)
        )
    }

    /// 圆形按钮：重置筛选等
    func exploreFrostedCircle(tint: Color) -> some View {
        background {
            ZStack {
                Circle()
                    .fill(.thinMaterial)
                Circle()
                    .fill(tint.opacity(0.05))
            }
        }
        .overlay(
            Circle()
                .stroke(ArcBackgroundSettings.shared.isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.18), lineWidth: 0.5)
        )
    }

    /// 空状态等圆角面板
    func exploreFrostedPanel(cornerRadius: CGFloat, tint: Color, material: Material = .thinMaterial) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background {
            ZStack {
                shape.fill(material)
                shape.fill(tint.opacity(0.05))
            }
        }
        .overlay(
            shape.stroke(ArcBackgroundSettings.shared.isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.2), lineWidth: 0.5)
        )
    }
}

// MARK: - 站点账号按钮（VSThemes / Pixiv 等需登录站点共用）

/// 探索页站点账号胶囊按钮（图标 + 文案 + hover 描边）。
/// 未登录显示「登录站点」，已登录显示绿勾 +「退出登录」，处理中显示自绘旋转指示器。
struct SiteAccountButton: View {
    let tint: Color
    let isLoggedIn: Bool
    let isBusy: Bool
    var isDisabled: Bool = false
    var compact: Bool = false
    let action: () async -> Void

    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @State private var isHovered = false

    private var labelText: String {
        if isBusy { return t("vsthemes.login.waiting") }
        return isLoggedIn ? t("vsthemes.logout.action") : t("vsthemes.login.action")
    }

    private var iconName: String {
        isLoggedIn ? "checkmark.circle.fill" : "person.crop.circle.badge.plus"
    }

    private var accentForeground: Color {
        if isLoggedIn { return LiquidGlassColors.onlineGreen }
        return arcSettings.primaryText.opacity(isHovered ? 0.94 : 0.78)
    }

    var body: some View {
        Button {
            guard !isBusy, !isDisabled else { return }
            Task { await action() }
        } label: {
            HStack(spacing: 6) {
                if isBusy {
                    SiteAccountBusySpinner(
                        diameter: compact ? 10 : 11,
                        color: tint
                    )
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: compact ? 10 : 11, weight: .semibold))
                        .foregroundStyle(accentForeground)
                }
                Text(labelText)
                    .font(.system(size: compact ? 11 : 12, weight: .semibold))
                    .foregroundStyle(isLoggedIn ? arcSettings.primaryText.opacity(0.9) : accentForeground)
                    .lineLimit(1)
            }
            .padding(.horizontal, compact ? 9 : 11)
            .padding(.vertical, compact ? 4 : 6)
            .liquidGlassSurface(.subtle, in: Capsule(), lightweight: true)
            .overlay {
                Capsule()
                    .fill(tint.opacity(isHovered ? 0.12 : 0))
                    .overlay {
                        Capsule()
                            .stroke(
                                arcSettings.isLightMode
                                    ? Color.black.opacity(isHovered ? 0.20 : 0.10)
                                    : Color.white.opacity(isHovered ? 0.28 : 0.14),
                                lineWidth: 0.5
                            )
                    }
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .disabled(isBusy || isDisabled)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}

/// 站点账户设置常驻胶囊按钮（视觉对齐 SiteAccountButton，位于「退出登录」右侧）。
struct SiteAccountSettingsButton: View {
    let tint: Color
    let isBusy: Bool
    var isDisabled: Bool = false
    let action: () async -> Void

    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @State private var isHovered = false

    var body: some View {
        Button {
            guard !isBusy, !isDisabled else { return }
            Task { await action() }
        } label: {
            HStack(spacing: 6) {
                if isBusy {
                    SiteAccountBusySpinner(diameter: 11, color: tint)
                } else {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(arcSettings.primaryText.opacity(isHovered ? 0.94 : 0.78))
                }
                Text(t("vsthemes.accountSettings.action"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(arcSettings.primaryText.opacity(isHovered ? 0.94 : 0.86))
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .liquidGlassSurface(.subtle, in: Capsule(), lightweight: true)
            .overlay {
                Capsule()
                    .fill(tint.opacity(isHovered ? 0.12 : 0))
                    .overlay {
                        Capsule()
                            .stroke(
                                arcSettings.isLightMode
                                    ? Color.black.opacity(isHovered ? 0.20 : 0.10)
                                    : Color.white.opacity(isHovered ? 0.28 : 0.14),
                                lineWidth: 0.5
                            )
                    }
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .disabled(isBusy || isDisabled)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}

/// 等待态指示器：纯 SwiftUI 自绘。
///
/// ⚠️ macOS 的 `ProgressView()` 由 `NSProgressIndicator` 承载，离屏渲染
/// （`ImageRenderer` / 快照）画不出来会退化成「符号缺失」占位图（橙底禁止符，
/// 2026-12-08 实测）。这里用 Canvas 画渐隐弧段，App 内与快照渲染完全一致，
/// 且颜色取自当前源的 tint，不依赖系统控件外观。
struct SiteAccountBusySpinner: View {
    var diameter: CGFloat = 11
    var color: Color = .white

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate
            let steps = 8
            let turn = Int(phase * 8) % steps
            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 - diameter * 0.14
                let lineWidth = max(1.1, diameter * 0.16)
                for index in 0..<steps {
                    let age = (index - turn + steps) % steps
                    let opacity = 0.22 + 0.78 * Double(steps - age) / Double(steps)
                    let angle = Double(index) / Double(steps) * 2 * .pi - .pi / 2
                    let inner = radius * 0.42
                    var path = Path()
                    path.move(to: CGPoint(
                        x: center.x + CGFloat(cos(angle)) * inner,
                        y: center.y + CGFloat(sin(angle)) * inner))
                    path.addLine(to: CGPoint(
                        x: center.x + CGFloat(cos(angle)) * radius,
                        y: center.y + CGFloat(sin(angle)) * radius))
                    ctx.stroke(
                        path,
                        with: .color(color.opacity(opacity)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                }
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityLabel(t("vsthemes.login.waiting"))
    }
}
