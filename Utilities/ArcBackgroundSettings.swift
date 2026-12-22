import SwiftUI
import AppKit
import Combine

// MARK: - Arc 风格背景模式

enum ArcThemeMode: String, CaseIterable, Identifiable {
    case light = "light"
    case dark = "dark"
    case system = "system"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        case .system: return "circle.lefthalf.filled"
        }
    }

    var label: String {
        switch self {
        case .light: return t("浅色")
        case .dark: return t("深色")
        case .system: return t("跟随系统")
        }
    }
}

// MARK: - Arc 背景设置管理器

@MainActor
final class ArcBackgroundSettings: ObservableObject {
    static let shared = ArcBackgroundSettings()

    /// 主题模式
    @Published var themeMode: ArcThemeMode = .dark
    /// 主色调（影响光晕和强调色）
    @Published var accentColor: Color = Color(hex: "8B5CF6")
    /// 磨砂强度 0.0~1.0
    @Published var frostedIntensity: Double = 0.55
    /// 是否启用桌面颗粒纹理
    @Published var grainTextureEnabled: Bool = false
    /// 桌面颗粒强度 0.0~1.0
    @Published var grainIntensity: Double = 0.5
    /// 点阵透明度
    @Published var dotGridOpacity: Double = 0.05
    /// 是否启用噪点纹理（桌面用）
    @Published var useNoiseTexture: Bool = false
    /// 简洁模式：开启后去掉背景氛围效果，使用纯黑背景
    @Published var compactMode: Bool = false

    // MARK: - 探索页独立颗粒强度（各自持久化）

    @Published var exploreGrainWallpaper: Double = 0.5
    @Published var exploreGrainAnime: Double = 0.5
    @Published var exploreGrainMedia: Double = 0.5
    @Published var exploreGrainIconStudio: Double = 0.5
    /// 当前实际是否为浅色模式（只读，由 themeMode + 系统主题计算）
    @Published private(set) var isLightMode: Bool = false

    /// 预设颜色盘
    let presetColors: [Color] = [
        Color(hex: "8B5CF6"), // 紫
        Color(hex: "EC4899"), // 粉
        Color(hex: "EF4444"), // 红
        Color(hex: "F97316"), // 橙
        Color(hex: "EAB308"), // 黄
        Color(hex: "22C55E"), // 绿
        Color(hex: "06B6D4"), // 青
        Color(hex: "3B82F6"), // 蓝
        Color(hex: "6366F1"), // 靛
        Color(hex: "78716C"), // 暖灰
    ]

    private var cancellables = Set<AnyCancellable>()
    private var isReloadingPreferences = false
    private var preferenceWriteGeneration: UInt64 = 0
    /// 解耦回调：由主 App / Helper 注入，用于把用户切换同步给 ThemeManager，
    /// 同时保持 ArcBackgroundSettings 可在独立回归测试中单独编译。
    var onUserThemeModeChange: ((ArcThemeMode) -> Void)?

    private init() {
        // 偏好由 App/Helper 启动完成后的恢复阶段显式读取，避免 singleton init 递归。
        DistributedNotificationCenter.default
            .publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLightMode()
            }
            .store(in: &cancellables)

        // 颗粒开关联动：grainTextureEnabled 控制桌面 useNoiseTexture
        $grainTextureEnabled
            .dropFirst()
            .filter { [weak self] _ in self?.isReloadingPreferences == false }
            .map { [weak self] enabled in (enabled, self?.preferenceWriteGeneration) }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled, generation in
                guard let self, let generation, generation == self.preferenceWriteGeneration else { return }
                self.useNoiseTexture = enabled
            }
            .store(in: &cancellables)

        // 持久化监听
        Publishers.MergeMany(
            $themeMode.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $accentColor.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $frostedIntensity.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $grainTextureEnabled.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $grainIntensity.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $dotGridOpacity.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $useNoiseTexture.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $compactMode.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $exploreGrainWallpaper.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $exploreGrainAnime.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $exploreGrainMedia.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $exploreGrainIconStudio.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .filter { [weak self] _ in self?.isReloadingPreferences == false }
        .map { [weak self] _ in self?.preferenceWriteGeneration }
        .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
        .sink { [weak self] generation in
            guard let self, let generation, generation == self.preferenceWriteGeneration else { return }
            self.saveSettings()
        }
        .store(in: &cancellables)
    }

    // MARK: - 派生颜色

    /// 背景基础色（Arc 风格：浅灰白或深灰黑）
    var baseBackground: Color {
        isLightMode ? Color(hex: "F5F5F0") : Color(hex: "121214")
    }

    /// 简洁模式背景色：随昼夜主题自适应
    var compactBackground: Color {
        isLightMode ? Color(hex: "F4F5F7") : Color(hex: "121214")
    }

    /// 表面色（面板底色倾向）
    var surfaceColor: Color {
        effectiveDarkText ? Color(hex: "1C1C1E") : Color(hex: "FFFFFF")
    }

    /// 当前实际是否使用深色底配浅色文字
    private var effectiveDarkText: Bool {
        !isLightMode
    }

    /// 主文字色
    var primaryText: Color {
        effectiveDarkText ? Color.white : Color(hex: "1A1A1A")
    }

    /// 次级文字色
    var secondaryText: Color {
        effectiveDarkText ? Color.white.opacity(0.7) : Color(hex: "666666")
    }

    /// 点阵颜色
    var dotColor: Color {
        effectiveDarkText ? Color.white : Color.black
    }

    /// 边框颜色
    var borderColor: Color {
        effectiveDarkText ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }

    /// 磨砂材质底色（用于非系统 Material 的 fallback）
    var frostedTint: Color {
        effectiveDarkText
            ? Color.white.opacity(0.08 + frostedIntensity * 0.12)
            : Color.white.opacity(0.45 + frostedIntensity * 0.3)
    }

    // MARK: - 操作

    func randomizeAccent() {
        accentColor = presetColors.randomElement() ?? accentColor
    }

    func setThemeMode(_ mode: ArcThemeMode) {
        themeMode = mode
        updateLightMode()
        if !isReloadingPreferences {
            // 离散主题切换立即落盘，避免 popover 快速关闭或 debounce 尚未触发时丢写。
            WaifuXPreferences.shared.set(mode.rawValue, forKey: "arc_theme_mode")
            onUserThemeModeChange?(mode)
        }
    }

    /// 由外部主题源（ThemeManager / 启动只读协调）同步模式，不回触发 onUserThemeModeChange。
    func applyExternalThemeMode(_ mode: ArcThemeMode, persist: Bool = false) {
        let wasReloading = isReloadingPreferences
        isReloadingPreferences = true
        defer { isReloadingPreferences = wasReloading }
        if themeMode != mode {
            themeMode = mode
        }
        updateLightMode()
        if persist {
            WaifuXPreferences.shared.set(mode.rawValue, forKey: "arc_theme_mode")
        }
    }

    private func updateLightMode() {
        switch themeMode {
        case .light:
            isLightMode = true
        case .dark:
            isLightMode = false
        case .system:
            if let app = NSApp {
                isLightMode = app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
            } else {
                isLightMode = false
            }
        }
    }

    // MARK: - 持久化

    func reloadFromPreferences() {
        // 同时失效旧的保存任务与 grain→noise 联动，保留云端导入的完整组合。
        preferenceWriteGeneration &+= 1
        isReloadingPreferences = true
        defer { isReloadingPreferences = false }
        loadSettings()
        updateLightMode()
    }

    private func loadSettings() {
        let defaults = WaifuXPreferences.shared
        if let raw = defaults.string(forKey: "arc_theme_mode"),
           let mode = ArcThemeMode(rawValue: raw) {
            themeMode = mode
        } else {
            themeMode = .dark
        }
        if let hex = defaults.string(forKey: "arc_accent_color") {
            accentColor = Color(hex: hex)
        }
        frostedIntensity = defaults.double(forKey: "arc_frosted_intensity").clamped(to: 0...1)
        if frostedIntensity == 0 { frostedIntensity = 0.55 }
        grainTextureEnabled = defaults.object(forKey: "grain_texture_enabled") as? Bool ?? false
        grainIntensity = defaults.double(forKey: "arc_grain_intensity").clamped(to: 0...1)
        if grainIntensity == 0 { grainIntensity = 0.5 }
        dotGridOpacity = defaults.double(forKey: "arc_dot_grid_opacity").clamped(to: 0...1)
        if dotGridOpacity == 0 { dotGridOpacity = 0.05 }
        useNoiseTexture = defaults.object(forKey: "arc_use_noise") as? Bool ?? false
        compactMode = defaults.object(forKey: "arc_compact_mode") as? Bool ?? false
        // 探索页独立颗粒强度
        let gw = defaults.double(forKey: "explore_grain_wallpaper")
        exploreGrainWallpaper = gw > 0 ? gw : 0.5
        let ga = defaults.double(forKey: "explore_grain_anime")
        exploreGrainAnime = ga > 0 ? ga : 0.5
        let gm = defaults.double(forKey: "explore_grain_media")
        exploreGrainMedia = gm > 0 ? gm : 0.5
        let gi = defaults.double(forKey: "explore_grain_icon_studio")
        exploreGrainIconStudio = gi > 0 ? gi : 0.5
    }

    private func saveSettings() {
        let defaults = WaifuXPreferences.shared
        defaults.set(themeMode.rawValue, forKey: "arc_theme_mode")
        defaults.set(accentColor.toHex() ?? "8B5CF6", forKey: "arc_accent_color")
        defaults.set(frostedIntensity, forKey: "arc_frosted_intensity")
        defaults.set(grainTextureEnabled, forKey: "grain_texture_enabled")
        defaults.set(grainIntensity, forKey: "arc_grain_intensity")
        defaults.set(dotGridOpacity, forKey: "arc_dot_grid_opacity")
        defaults.set(useNoiseTexture, forKey: "arc_use_noise")
        defaults.set(compactMode, forKey: "arc_compact_mode")
        // 探索页独立颗粒强度
        defaults.set(exploreGrainWallpaper, forKey: "explore_grain_wallpaper")
        defaults.set(exploreGrainAnime, forKey: "explore_grain_anime")
        defaults.set(exploreGrainMedia, forKey: "explore_grain_media")
        defaults.set(exploreGrainIconStudio, forKey: "explore_grain_icon_studio")
    }
}

// MARK: - 辅助

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

private extension Color {
    func toHex() -> String? {
        let nsColor = NSColor(self)
        guard let rgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        let r = Int(rgb.redComponent * 255)
        let g = Int(rgb.greenComponent * 255)
        let b = Int(rgb.blueComponent * 255)
        return String(format: "%02X%02X%02X", r, g, b)
    }
}
