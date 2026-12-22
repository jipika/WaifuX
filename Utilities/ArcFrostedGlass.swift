import SwiftUI
import AppKit

// MARK: - 环境值：Arc 浅色模式

private struct ArcIsLightModeKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var arcIsLightMode: Bool {
        get { self[ArcIsLightModeKey.self] }
        set { self[ArcIsLightModeKey.self] = newValue }
    }
}

// MARK: - Arc 自适应文字颜色工具

struct ArcTextColors {
    let isLightMode: Bool
    var primary: Color { isLightMode ? Color(hex: "16171A") : .white }
    var secondary: Color { isLightMode ? Color(hex: "555861") : Color.white.opacity(0.7) }
    var tertiary: Color { isLightMode ? Color(hex: "7A7E8A") : Color.white.opacity(0.5) }
    var quaternary: Color { isLightMode ? Color(hex: "9FA5B2") : Color.white.opacity(0.35) }
    var border: Color { isLightMode ? Color.black.opacity(0.09) : Color.white.opacity(0.12) }
    var surfaceFill: Color { isLightMode ? Color.white.opacity(0.84) : Color.white.opacity(0.06) }
    var controlFill: Color { isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08) }
    var controlHoverFill: Color { isLightMode ? Color.black.opacity(0.09) : Color.white.opacity(0.14) }
}

// MARK: - 平铺图案 overlay（仅用于点阵等固定图案）

struct TiledPatternOverlay: NSViewRepresentable {
    let image: NSImage
    let opacity: Double

    func makeNSView(context: Context) -> NSView {
        TiledPatternView(image: image, opacity: opacity)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? TiledPatternView else { return }
        view.image = image
        view.opacity = opacity
        view.needsDisplay = true
    }
}

private final class TiledPatternView: NSView {
    var image: NSImage
    var opacity: Double

    init(image: NSImage, opacity: Double) {
        self.image = image
        self.opacity = opacity
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard opacity > 0.001 else { return }

        let imgSize = image.size
        let bounds = self.bounds
        let frac = CGFloat(opacity)

        var y: CGFloat = 0
        while y < bounds.maxY {
            var x: CGFloat = 0
            while x < bounds.maxX {
                image.draw(in: NSRect(x: x, y: y, width: imgSize.width, height: imgSize.height),
                           from: NSRect(origin: .zero, size: imgSize),
                           operation: .sourceOver,
                           fraction: frac)
                x += imgSize.width
            }
            y += imgSize.height
        }
    }
}

// MARK: - CIFilter 胶片颗粒蒙层（静态纹理，无动画）

/// 细腻噪点肌理：生成一次缓存复用，无抖动无闪烁
struct GrainOverlay: NSViewRepresentable {
    let opacity: Double

    func makeNSView(context: Context) -> NSView {
        let v = GrainOverlayNSView()
        v.opacity = opacity
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? GrainOverlayNSView else { return }
        view.opacity = opacity
    }
}

final class GrainOverlayNSView: NSView {
    var opacity: Double = 0.18 {
        didSet { layer?.opacity = Float(opacity) }
    }

    /// 缓存的颗粒纹理（全局共享，只生成一次）
    private static var cachedGrainImage: CGImage?
    private static let tilePointSize = CGSize(width: 2048, height: 2048)

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        if window != nil {
            setupGrain()
        }
    }

    private func setupGrain() {
        guard let layer = self.layer else { return }

        if Self.cachedGrainImage == nil {
            Self.cachedGrainImage = Self.generateFineGrainTexture(size: Self.tilePointSize)
        }
        layer.contents = Self.cachedGrainImage
        layer.contentsGravity = .resizeAspectFill
        layer.opacity = Float(opacity)
    }

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        layer?.frame = bounds
    }

    /// 生成细腻灰度噪点纹理（以 0.5 为中心，用于 softLight 混合）
    ///
    /// softLight 混合：0.5 中性灰不偏移，>0.5 提亮，<0.5 压暗。
    /// 产生的明暗变化保留底层色调，不引入灰色。
    private static func generateFineGrainTexture(size: CGSize) -> CGImage? {
        guard size.width > 0, size.height > 0 else { return nil }

        let context = CIContext(options: [.workingColorSpace: NSNull()])

        // 1. 基础白噪声
        guard let noiseFilter = CIFilter(name: "CIRandomGenerator") else { return nil }
        let margin: CGFloat = 4
        let noiseSize = CGSize(width: size.width + margin * 2, height: size.height + margin * 2)
        let baseNoise = noiseFilter.outputImage?.cropped(to: CGRect(origin: .zero, size: noiseSize))
            ?? CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))

        // 2. 柔化：0.6px 让单像素噪点变成 2~3px 的有机颗粒簇
        guard let blurFilter = CIFilter(name: "CIGaussianBlur") else { return nil }
        blurFilter.setValue(baseNoise, forKey: kCIInputImageKey)
        blurFilter.setValue(0.6, forKey: kCIInputRadiusKey)
        let blurred = blurFilter.outputImage ?? baseNoise

        // 3. 温和对比：以 0.5 为中心
        guard let contrastFilter = CIFilter(name: "CIColorControls") else { return nil }
        contrastFilter.setValue(blurred, forKey: kCIInputImageKey)
        contrastFilter.setValue(1.3, forKey: kCIInputContrastKey)
        contrastFilter.setValue(0.0, forKey: kCIInputBrightnessKey)
        contrastFilter.setValue(0.0, forKey: kCIInputSaturationKey)
        let grain = contrastFilter.outputImage ?? blurred

        let final = grain.cropped(to: CGRect(origin: CGPoint(x: margin, y: margin), size: size))
        return context.createCGImage(final, from: final.extent)
    }
}

// MARK: - 点阵纹理平铺图（生成一次复用）

enum ArcDotGridTile {
    private static func makeDotGrid(color: NSColor) -> NSImage {
        let spacing: CGFloat = 14
        let dotSize: CGFloat = 1.2
        let size = NSSize(width: spacing, height: spacing)
        return NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(color.cgColor)
            let dotRect = CGRect(
                x: (spacing - dotSize) / 2,
                y: (spacing - dotSize) / 2,
                width: dotSize,
                height: dotSize
            )
            ctx.fillEllipse(in: dotRect)
            return true
        }
    }
    
    static let whiteImage: NSImage = makeDotGrid(color: .white)
    static let blackImage: NSImage = makeDotGrid(color: .black)
}

// MARK: - Arc 风格毛玻璃修饰器

/// 高透光、浅色基调、带颗粒噪点的 Arc 风格磨砂玻璃
struct ArcFrostedModifier: ViewModifier {
    let cornerRadius: CGFloat
    let intensity: Double  // 0.0~1.0，控制磨砂浓度
    let isLightMode: Bool
    let accentColor: Color
    let useNoise: Bool

    func body(content: Content) -> some View {
        content
            .background(
                ArcFrostedBackground(
                    cornerRadius: cornerRadius,
                    intensity: intensity,
                    isLightMode: isLightMode,
                    accentColor: accentColor,
                    useNoise: useNoise
                )
            )
    }
}

/// Arc 风格磨砂背景层（可独立使用）
struct ArcFrostedBackground: View {
    let cornerRadius: CGFloat
    let intensity: Double
    let isLightMode: Bool
    let accentColor: Color
    let useNoise: Bool

    /// 材质透明度：Arc 风格高透光
    private var materialOpacity: Double {
        isLightMode
            ? 0.22 + intensity * 0.18   // 浅色: 保持高透磨砂，不变成实心白底
            : 0.10 + intensity * 0.20   // 深色: 0.10~0.30
    }

    /// 色调层透明度
    private var tintOpacity: Double {
        isLightMode ? intensity * 0.08 : intensity * 0.06
    }

    /// 高光强度
    private var highlightOpacity: Double {
        isLightMode ? 0.16 + intensity * 0.10 : intensity * 0.08
    }

    /// 边框透明度
    private var borderOpacity: Double {
        isLightMode ? 0.10 + intensity * 0.06 : 0.2 + intensity * 0.15
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        ZStack {
            // 1. 系统材质层（提供基础模糊）
            shape
                .fill(.ultraThinMaterial)
                .opacity(materialOpacity)

            // 2. 色调层（微着色）
            shape
                .fill(accentColor.opacity(tintOpacity))

            // 3. 顶部高光（模拟玻璃反光）
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(highlightOpacity),
                            Color.white.opacity(highlightOpacity * 0.3),
                            Color.clear
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            // 4. 噪点纹理层（softLight 保留色调的明暗变化）
            if useNoise {
                GrainOverlay(opacity: isLightMode ? 0.10 : 0.18)
                .blendMode(.softLight)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(shape)
            }
        }
        .overlay(
            // 内边框：浅色用柔黑轮廓避免白底融边，深色保留顶部亮边
            shape
                .stroke(
                    LinearGradient(
                        colors: isLightMode
                            ? [
                                Color.black.opacity(borderOpacity),
                                Color.black.opacity(borderOpacity * 0.55)
                            ]
                            : [
                                Color.white.opacity(borderOpacity),
                                Color.white.opacity(borderOpacity * 0.3)
                            ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
        )
        .clipShape(shape)
    }
}

// MARK: - Arc 风格点阵背景

struct ArcDotGridBackground: View {
    let isLightMode: Bool
    let dotOpacity: Double

    var body: some View {
        Image(nsImage: isLightMode ? ArcDotGridTile.blackImage : ArcDotGridTile.whiteImage)
            .resizable(resizingMode: .tile)
            .opacity(dotOpacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

// MARK: - Arc 风格氛围背景（卡片图片 + 高透光磨砂质感）

struct ArcAtmosphereBackground: View {
    let tint: ExploreAtmosphereTint
    let referenceImage: NSImage?
    let isLightMode: Bool
    let dotGridOpacity: Double
    let useNoise: Bool
    /// 颗粒度强度（0.0~1.0），控制噪点纹理的可见度
    let grainIntensity: Double
    /// 动态壁纸正在播放或列表高速滚动时启用：减少大半径模糊、噪点与图片散射，降低 WindowServer/GPU 压力。
    var lightweight: Bool = false

    /// 使用传入的 tint 颜色（来自各页首张卡片采样），让每个探索页背景色独立
    private var primaryGlow: Color { tint.primary }
    private var secondaryGlow: Color { tint.secondary }
    private var tertiaryGlow: Color { tint.tertiary }
    private var primaryOpacity: Double { isLightMode ? 0.48 : 0.42 }
    private var secondaryOpacity: Double { isLightMode ? 0.38 : 0.32 }
    private var tertiaryOpacity: Double { isLightMode ? 0.30 : 0.24 }

    var body: some View {
        ZStack {
            // 1. 底色：浅色用柔雾冷灰而非刺眼纯白，让氛围光晕和壁纸模糊有层次感
            (isLightMode ? Color(hex: "E8ECF2") : Color(hex: "121214"))
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // 2. 壁纸模糊底图 + 多层氛围光晕（外层调用方已 .drawingGroup 缓存为静态 Metal 纹理，滚动零重算）
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                ZStack {
                    if !lightweight, let referenceImage {
                        Image(nsImage: referenceImage)
                            .resizable()
                            .interpolation(.low)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: w, height: h)
                            .clipped()
                            .blur(radius: 44, opaque: true)
                            .saturation(isLightMode ? 1.35 : 1.25)
                            .opacity(isLightMode ? 0.36 : 0.22)

                        if isLightMode {
                            // 轻柔雾纱：保留模糊色彩层次，同时兜底深色封面下的深色文字可读性
                            Color(hex: "F2F5FA").opacity(0.18)
                        }
                    }

                    RadialGradient(
                        colors: [
                            primaryGlow.opacity(primaryOpacity),
                            primaryGlow.opacity(primaryOpacity * 0.38),
                            Color.clear
                        ],
                        center: .topLeading,
                        startRadius: 10,
                        endRadius: max(w, h) * 0.85
                    )

                    RadialGradient(
                        colors: [
                            secondaryGlow.opacity(secondaryOpacity),
                            secondaryGlow.opacity(secondaryOpacity * 0.34),
                            Color.clear
                        ],
                        center: .bottomTrailing,
                        startRadius: 12,
                        endRadius: max(w, h) * 0.78
                    )

                    RadialGradient(
                        colors: [
                            tertiaryGlow.opacity(tertiaryOpacity),
                            tertiaryGlow.opacity(tertiaryOpacity * 0.30),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.22, y: 0.82),
                        startRadius: 24,
                        endRadius: max(w, h) * 0.60
                    )

                    LinearGradient(
                        colors: [
                            primaryGlow.opacity(isLightMode ? 0.16 : 0.12),
                            Color.clear,
                            secondaryGlow.opacity(isLightMode ? 0.14 : 0.10)
                        ],
                        startPoint: .topTrailing,
                        endPoint: .bottomLeading
                    )

                    if !isLightMode {
                        RadialGradient(
                            colors: [
                                Color.white.opacity(0.05),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: max(w, h) * 0.62
                        )
                    }
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // 3. 暗模式：顶部微光 + 底部渐暗，增加深度
            if !isLightMode {
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.03),
                        Color.clear,
                        Color.black.opacity(0.18)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            // 4. 点阵纹理
            ArcDotGridBackground(
                isLightMode: isLightMode,
                dotOpacity: 0.014 + dotGridOpacity * 0.020
            )

            // 5. 噪点纹理
            if useNoise {
                Image(nsImage: GrainTextureTile.image)
                    .resizable(resizingMode: .tile)
                    .interpolation(.none)
                    .opacity(grainIntensity * (isLightMode ? 0.24 : 0.20))
                    .blendMode(.softLight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - View 扩展

extension View {
    /// Arc 风格磨砂玻璃（高透光、浅色基调、带颗粒噪点）
    func arcFrostedGlass(
        cornerRadius: CGFloat = 20,
        intensity: Double = 0.55,
        isLightMode: Bool = false,
        accentColor: Color = Color(hex: "8B5CF6"),
        useNoise: Bool = true
    ) -> some View {
        modifier(ArcFrostedModifier(
            cornerRadius: cornerRadius,
            intensity: intensity,
            isLightMode: isLightMode,
            accentColor: accentColor,
            useNoise: useNoise
        ))
    }

    /// Arc 风格胶囊磨砂（默认无噪点，按钮/标签用）
    func arcFrostedCapsule(
        intensity: Double = 0.55,
        isLightMode: Bool = false,
        accentColor: Color = Color(hex: "8B5CF6"),
        useNoise: Bool = false
    ) -> some View {
        modifier(ArcFrostedCapsuleModifier(
            intensity: intensity,
            isLightMode: isLightMode,
            accentColor: accentColor,
            useNoise: useNoise
        ))
    }

    /// Arc 风格圆形按钮（默认无噪点）
    func arcFrostedCircle(
        intensity: Double = 0.55,
        isLightMode: Bool = false,
        accentColor: Color = Color(hex: "8B5CF6"),
        useNoise: Bool = false
    ) -> some View {
        modifier(ArcFrostedCircleModifier(
            intensity: intensity,
            isLightMode: isLightMode,
            accentColor: accentColor,
            useNoise: useNoise
        ))
    }
}

// MARK: - 形状专用修饰器

struct ArcFrostedCapsuleModifier: ViewModifier {
    let intensity: Double
    let isLightMode: Bool
    let accentColor: Color
    let useNoise: Bool

    func body(content: Content) -> some View {
        content
            .background(
                ArcFrostedBackground(
                    cornerRadius: 9999,
                    intensity: intensity,
                    isLightMode: isLightMode,
                    accentColor: accentColor,
                    useNoise: false // 按钮不显示颗粒效果
                )
            )
    }
}

struct ArcFrostedCircleModifier: ViewModifier {
    let intensity: Double
    let isLightMode: Bool
    let accentColor: Color
    let useNoise: Bool

    func body(content: Content) -> some View {
        content
            .background(
                ArcFrostedBackground(
                    cornerRadius: 9999,
                    intensity: intensity,
                    isLightMode: isLightMode,
                    accentColor: accentColor,
                    useNoise: false // 按钮不显示颗粒效果
                )
            )
    }
}
