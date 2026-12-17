import Foundation
import CoreGraphics

// MARK: - 桌搭工坊核心模型
//
// 纯值类型，不依赖 SwiftUI / AppKit，便于离线 swiftc 回归与渲染 harness 复用。
// 所有几何常量以概念稿原生分辨率 1672×941 为基准。

public struct DeskStudioCanvasSize: Equatable, Sendable {
    public var width: CGFloat
    public var height: CGFloat
    public static let reference = DeskStudioCanvasSize(width: 1672, height: 941)

    public init(width: CGFloat, height: CGFloat) {
        self.width = width
        self.height = height
    }

    public var cgSize: CGSize { CGSize(width: width, height: height) }
    public var aspect: CGFloat { width / max(height, 1) }
}

// MARK: - 产品与标签

public enum DeskStudioProduct: String, CaseIterable, Codable, Sendable, Identifiable {
    case mat
    case keycap
    case figurine
    case monitor

    public var id: String { rawValue }

    /// 底部控制坞展示的三枚标签（显示器只在场景热点/特写中出现，不在坞内）。
    public static let dockCases: [DeskStudioProduct] = [.mat, .keycap, .figurine]

    public var localizationKey: String {
        switch self {
        case .mat: return "desk.product.mat"
        case .keycap: return "desk.product.keycap"
        case .figurine: return "desk.product.figurine"
        case .monitor: return "desk.product.monitor"
        }
    }

    public var thumbnailName: String {
        switch self {
        case .mat: return "thumb_mat"
        case .keycap: return "thumb_keyboard"
        case .figurine: return "thumb_figurine"
        case .monitor: return "thumb_mat"
        }
    }
}

// MARK: - 景别

public enum DeskStudioViewingMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case panorama
    case overhead
    case closeup

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .panorama: return "desk.view.panorama"
        case .overhead: return "desk.view.overhead"
        case .closeup: return "desk.view.closeup"
        }
    }

    public var symbolName: String {
        switch self {
        case .panorama: return "display"
        case .overhead: return "rectangle.topthird.inset.filled"
        case .closeup: return "viewfinder"
        }
    }
}

/// 景别取景：以归一化中心 + 放大倍数表示，SwiftUI 侧用 scaleEffect/offset 或锚点缩放实现。
public struct DeskStudioCamera: Equatable, Sendable {
    public var zoom: CGFloat
    /// 归一化焦点（0…1，左上为原点）。
    public var focusX: CGFloat
    public var focusY: CGFloat

    public static let panorama = DeskStudioCamera(zoom: 1.0, focusX: 0.5, focusY: 0.5)

    public init(zoom: CGFloat, focusX: CGFloat, focusY: CGFloat) {
        self.zoom = zoom
        self.focusX = focusX
        self.focusY = focusY
    }

    public static func camera(for mode: DeskStudioViewingMode, product: DeskStudioProduct, matSpec: DeskStudioMatSpec = .defaultMM) -> DeskStudioCamera {
        switch mode {
        case .panorama:
            return .panorama
        case .overhead:
            return DeskStudioCamera(zoom: 1.55, focusX: 0.5, focusY: 0.80)
        case .closeup:
            return closeupCamera(for: product, matSpec: matSpec)
        }
    }

    public static func closeupCamera(
        for product: DeskStudioProduct,
        matSpec: DeskStudioMatSpec = .defaultMM
    ) -> DeskStudioCamera {
        switch product {
        case .monitor:
            return DeskStudioCamera(zoom: 2.25, focusX: 0.5, focusY: 0.31)
        case .mat:
            if matSpec.isMousePadOnly {
                return DeskStudioCamera(zoom: 2.35, focusX: 0.78, focusY: 0.76)
            }
            return DeskStudioCamera(zoom: 2.25, focusX: 0.5, focusY: 0.80)
        case .keycap:
            return DeskStudioCamera(zoom: 2.6, focusX: 0.5, focusY: 0.725)
        case .figurine:
            return DeskStudioCamera(zoom: 2.7, focusX: 0.205, focusY: 0.52)
        }
    }

    /// 场景画框上的视觉变换：将焦点平移到画框中心并放大。
    /// 返回 (scale, offsetX, offsetY) 均为相对于画框尺寸的比例。
    public func transformValues() -> (scale: CGFloat, offsetX: CGFloat, offsetY: CGFloat) {
        let z = max(1, zoom)
        let ox = -(focusX - 0.5) * z
        let oy = -(focusY - 0.5) * z
        return (z, ox, oy)
    }

    public var transform: (scale: CGFloat, offsetX: CGFloat, offsetY: CGFloat) {
        transformValues()
    }
}

// MARK: - 桌垫规格

public struct DeskStudioMatSpec: Equatable, Sendable, Codable, Identifiable, Hashable {
    public var widthMM: Int
    public var heightMM: Int
    public var thicknessMM: Int

    public var id: String { "\(widthMM)x\(heightMM)" }

    public static let defaultMM = DeskStudioMatSpec(widthMM: 900, heightMM: 400, thicknessMM: 4)
    public static let mousePadSmallMM = DeskStudioMatSpec(widthMM: 300, heightMM: 250, thicknessMM: 4)
    public static let all: [DeskStudioMatSpec] = [
        DeskStudioMatSpec(widthMM: 900, heightMM: 400, thicknessMM: 4),
        DeskStudioMatSpec(widthMM: 800, heightMM: 300, thicknessMM: 4),
        DeskStudioMatSpec(widthMM: 600, heightMM: 300, thicknessMM: 4),
        DeskStudioMatSpec(widthMM: 300, heightMM: 250, thicknessMM: 4),
    ]
    public static let printDPI: Double = 300
    /// 长边像素上限，避免超大画幅导致内存峰值。
    public static let maxPixelEdge: Int = 12000

    public init(widthMM: Int, heightMM: Int, thicknessMM: Int = 4) {
        self.widthMM = max(1, widthMM)
        self.heightMM = max(1, heightMM)
        self.thicknessMM = max(1, thicknessMM)
    }

    public var title: String { "\(widthMM) × \(heightMM) mm" }

    /// 是否为右侧单鼠标使用的小尺寸鼠标垫（≤ 450 mm 宽，放在键盘右侧鼠标活动区）。
    public var isMousePadOnly: Bool { widthMM <= 450 }

    public var aspect: CGFloat { CGFloat(widthMM) / CGFloat(max(heightMM, 1)) }

    /// 300 DPI 印刷像素（未封顶）。
    public var rawPrintPixels: (width: Int, height: Int) {
        let w = Int((Double(widthMM) / 25.4 * Self.printDPI).rounded())
        let h = Int((Double(heightMM) / 25.4 * Self.printDPI).rounded())
        return (max(1, w), max(1, h))
    }

    /// 300 DPI 印刷像素，长边封顶 maxPixelEdge。返回像素与有效 DPI。
    public var printPixels: (width: Int, height: Int, dpi: Double) {
        let raw = rawPrintPixels
        let longEdge = max(raw.width, raw.height)
        if longEdge > Self.maxPixelEdge {
            let scale = Double(Self.maxPixelEdge) / Double(longEdge)
            let w = max(1, Int((Double(raw.width) * scale).rounded()))
            let h = max(1, Int((Double(raw.height) * scale).rounded()))
            let dpi = Self.printDPI * scale
            return (w, h, dpi)
        }
        return (raw.width, raw.height, Self.printDPI)
    }

    public var effectivePixelSize: (width: Int, height: Int) {
        let p = printPixels
        return (p.width, p.height)
    }
}

// MARK: - 氛围

public enum DeskStudioAmbient: String, CaseIterable, Codable, Sendable, Identifiable {
    case evening
    case night

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .evening: return "desk.ambient.evening"
        case .night: return "desk.ambient.night"
        }
    }

    public var symbolName: String {
        switch self {
        case .evening: return "sun.max"
        case .night: return "moon.stars"
        }
    }

    public mutating func toggle() {
        self = self == .evening ? .night : .evening
    }
}

// MARK: - 3D 样板间主题（VR 看房式多风格房间）

public enum DeskStudioRoomTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    /// 暖光胡桃木书房（默认）
    case walnutDusk
    /// 暗夜赛博石板桌面
    case midnightCyber
    /// 极简浅橡木白桌
    case minimalistDaylight

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .walnutDusk: return "desk.room.walnutDusk"
        case .midnightCyber: return "desk.room.midnightCyber"
        case .minimalistDaylight: return "desk.room.minimalistDaylight"
        }
    }

    public var subtitleKey: String {
        switch self {
        case .walnutDusk: return "desk.room.walnutDusk.sub"
        case .midnightCyber: return "desk.room.midnightCyber.sub"
        case .minimalistDaylight: return "desk.room.minimalistDaylight.sub"
        }
    }

    public var symbolName: String {
        switch self {
        case .walnutDusk: return "lamp.desk.fill"
        case .midnightCyber: return "sparkles"
        case .minimalistDaylight: return "sun.horizon.fill"
        }
    }
}

// MARK: - 3D 轨道相机与真实毫米物理布局（1 单位 = 1 米）

public struct DeskStudio3DCameraPose: Equatable, Sendable {
    /// 水平方位角（弧度，0 表示正对书桌前方 +Z 方向，正值向右绕行）。
    public var yaw: Float
    /// 俯仰角（弧度，负值向下俯视；例如 -0.45 约 26° 俯视，-1.54 约 88° 正俯视）。
    public var pitch: Float
    /// 相机到目标点的距离（米）。
    public var distance: Float
    /// 相机注视目标点（米，桌面顶面 y = 0，桌面中心 x = 0, z = 0）。
    public var targetX: Float
    public var targetY: Float
    public var targetZ: Float
    /// 垂直视场角（度）。
    public var fov: CGFloat

    public static let minDistance: Float = 0.20
    public static let maxDistance: Float = 2.15
    public static let minPitch: Float = -1.54   // ~ -88.2° 正俯视，避免万向节死锁
    public static let maxPitch: Float = -0.06   // ~ -3.4° 贴桌低机位，不穿到桌底

    public init(
        yaw: Float,
        pitch: Float,
        distance: Float,
        targetX: Float,
        targetY: Float,
        targetZ: Float,
        fov: CGFloat = 38
    ) {
        self.yaw = yaw
        self.pitch = pitch
        self.distance = distance
        self.targetX = targetX
        self.targetY = targetY
        self.targetZ = targetZ
        self.fov = fov
    }

    public func clamped() -> DeskStudio3DCameraPose {
        DeskStudio3DCameraPose(
            yaw: yaw,
            pitch: min(Self.maxPitch, max(Self.minPitch, pitch)),
            distance: min(Self.maxDistance, max(Self.minDistance, distance)),
            targetX: min(0.65, max(-0.65, targetX)),
            targetY: min(0.55, max(-0.05, targetY)),
            targetZ: min(0.45, max(-0.40, targetZ)),
            fov: min(65, max(24, fov))
        )
    }

    /// 球坐标转相机世界坐标（SceneKit 右手系：+X 右，+Y 上，+Z 面向观察者）。
    public var eyePosition: (x: Float, y: Float, z: Float) {
        let cosPitch = cosf(pitch)
        let sinPitch = sinf(pitch)
        let x = targetX + distance * cosPitch * sinf(yaw)
        let y = targetY - distance * sinPitch
        let z = targetZ + distance * cosPitch * cosf(yaw)
        return (x, y, z)
    }

    /// 预设 3D 运镜机位（全景 / 正俯视 / 单品特写）。
    public static func preset(
        for mode: DeskStudioViewingMode,
        product: DeskStudioProduct,
        matSpec: DeskStudioMatSpec = .defaultMM
    ) -> DeskStudio3DCameraPose {
        switch mode {
        case .panorama:
            return DeskStudio3DCameraPose(
                yaw: -0.14,
                pitch: -0.34,
                distance: 1.24,
                targetX: 0.0,
                targetY: 0.145,
                targetZ: 0.03,
                fov: 38
            )
        case .overhead:
            let matPos = DeskStudio3DLayout.matPlacement(for: matSpec)
            let dist: Float = matSpec.isMousePadOnly ? 0.62 : 0.96
            return DeskStudio3DCameraPose(
                yaw: 0.0,
                pitch: -1.52,
                distance: dist,
                targetX: matSpec.isMousePadOnly ? matPos.centerX : 0.0,
                targetY: 0.004,
                targetZ: matPos.centerZ,
                fov: 38
            )
        case .closeup:
            switch product {
            case .mat:
                let matPos = DeskStudio3DLayout.matPlacement(for: matSpec)
                if matSpec.isMousePadOnly {
                    return DeskStudio3DCameraPose(
                        yaw: 0.24,
                        pitch: -0.62,
                        distance: 0.44,
                        targetX: matPos.centerX,
                        targetY: 0.004,
                        targetZ: matPos.centerZ,
                        fov: 36
                    )
                }
                return DeskStudio3DCameraPose(
                    yaw: -0.22,
                    pitch: -0.56,
                    distance: 0.70,
                    targetX: matPos.centerX + 0.04,
                    targetY: 0.004,
                    targetZ: matPos.centerZ + 0.02,
                    fov: 37
                )
            case .keycap:
                return DeskStudio3DCameraPose(
                    yaw: -0.20,
                    pitch: -0.58,
                    distance: 0.36,
                    targetX: DeskStudio3DLayout.keyboardCenterX,
                    targetY: 0.018,
                    targetZ: DeskStudio3DLayout.keyboardCenterZ,
                    fov: 34
                )
            case .figurine:
                return DeskStudio3DCameraPose(
                    yaw: 0.30,
                    pitch: -0.24,
                    distance: 0.34,
                    targetX: DeskStudio3DLayout.figurineCenterX,
                    targetY: 0.078,
                    targetZ: DeskStudio3DLayout.figurineCenterZ,
                    fov: 34
                )
            case .monitor:
                return DeskStudio3DCameraPose(
                    yaw: 0.0,
                    pitch: -0.09,
                    distance: 0.78,
                    targetX: 0.0,
                    targetY: DeskStudio3DLayout.monitorCenterY,
                    targetZ: DeskStudio3DLayout.monitorCenterZ,
                    fov: 36
                )
            }
        }
    }
}

public struct DeskStudio3DMatPlacement: Equatable, Sendable {
    public var widthM: Float
    public var depthM: Float
    public var thicknessM: Float
    public var centerX: Float
    public var centerZ: Float

    public var minX: Float { centerX - widthM * 0.5 }
    public var maxX: Float { centerX + widthM * 0.5 }
    public var minZ: Float { centerZ - depthM * 0.5 }
    public var maxZ: Float { centerZ + depthM * 0.5 }

    public func contains(x: Float, z: Float, margin: Float = 0.01) -> Bool {
        x >= minX + margin && x <= maxX - margin && z >= minZ + margin && z <= maxZ - margin
    }
}

/// 桌搭 3D 空间物理尺寸与坐标常量（单位：米，桌面顶面 y = 0）。
public enum DeskStudio3DLayout {
    public static let deskWidth: Float = 1.44
    public static let deskDepth: Float = 0.72
    public static let deskThickness: Float = 0.034
    public static let floorY: Float = -0.74
    public static let backWallZ: Float = -0.37

    // 27" 16:9 Studio Display 物理尺寸
    public static let monitorScreenWidth: Float = 0.597
    public static let monitorScreenHeight: Float = 0.336
    public static let monitorCenterY: Float = 0.335
    public static let monitorCenterZ: Float = -0.185

    // 65%（67 键）机械键盘物理中心（米）
    public static let keyboardWidth: Float = 0.316
    public static let keyboardDepth: Float = 0.114
    public static let keyboardCenterX: Float = -0.068
    public static let keyboardCenterZ: Float = 0.098

    // 人体工学无线鼠标物理中心（米）
    public static let mouseCenterX: Float = 0.258
    public static let mouseCenterZ: Float = 0.118

    // 3D 亚克力立牌/手办底座中心（米）：稳落在 900×400 桌垫左侧胡桃木桌面上，不骑边
    public static let figurineCenterX: Float = -0.530
    public static let figurineCenterZ: Float = 0.010

    // 左侧架构师台灯与右侧小绿植
    public static let lampBaseX: Float = -0.615
    public static let lampBaseZ: Float = -0.215
    public static let plantBaseX: Float = 0.565
    public static let plantBaseZ: Float = -0.175

    /// 按桌垫物理毫米规格计算真实的 3D 尺寸和落位（大/中尺寸托住键鼠，300×250 小垫放右侧鼠标区）。
    public static func matPlacement(for spec: DeskStudioMatSpec) -> DeskStudio3DMatPlacement {
        let w = Float(spec.widthMM) / 1000.0
        let d = Float(spec.heightMM) / 1000.0
        let t = max(0.002, Float(spec.thicknessMM) / 1000.0)
        if spec.isMousePadOnly {
            return DeskStudio3DMatPlacement(
                widthM: w,
                depthM: d,
                thicknessM: t,
                centerX: 0.265,
                centerZ: 0.115
            )
        }
        switch spec.widthMM {
        case ..<700:
            // 600×300：偏右紧凑布局，完整托住键盘（-0.226..+0.090）与鼠标（+0.258）
            return DeskStudio3DMatPlacement(
                widthM: w,
                depthM: d,
                thicknessM: t,
                centerX: 0.050,
                centerZ: 0.105
            )
        case ..<850:
            // 800×300：围绕键鼠居中对齐
            return DeskStudio3DMatPlacement(
                widthM: w,
                depthM: d,
                thicknessM: t,
                centerX: 0.025,
                centerZ: 0.105
            )
        default:
            // 900×400 全桌垫
            return DeskStudio3DMatPlacement(
                widthM: w,
                depthM: d,
                thicknessM: t,
                centerX: 0.0,
                centerZ: 0.095
            )
        }
    }

    /// 给定桌面 (x, z) 处应落地的 Y 高度：若桌垫可见且覆盖该点则自动抬升到桌垫顶面，避免任何穿模。
    public static func surfaceY(x: Float, z: Float, matSpec: DeskStudioMatSpec, hideMat: Bool) -> Float {
        guard !hideMat else { return 0 }
        let placement = matPlacement(for: matSpec)
        return placement.contains(x: x, z: z) ? placement.thicknessM : 0
    }
}

// MARK: - 画作来源

public enum DeskStudioSourceMode: String, Codable, Sendable {
    case followWallpaper
    case sample
    case customPrint
    /// 从壁纸详情页带入的单张画作（本地文件路径），不影响其他来源。
    case detailArtwork
}

// MARK: - 键帽定制规格

public enum DeskStudioKeycapStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    /// 全套 67 键热升华印图（默认）
    case fullSet
    /// 仅空格键单键热升华印图
    case spacebar

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .fullSet: return "desk.spec.keycap.full"
        case .spacebar: return "desk.spec.keycap"
        }
    }

    public var subtitleKey: String {
        switch self {
        case .fullSet: return "desk.spec.keycap.full.sub"
        case .spacebar: return "desk.spec.keycap.sub"
        }
    }
}

// MARK: - 画作比例自适应模式与构图目标

public enum DeskStudioFitMode: String, CaseIterable, Codable, Sendable, Identifiable {
    /// 等比铺满目标画幅（居中裁剪，无黑边）
    case fill
    /// 完整保留原图比例，留白区以放大柔化的同画作衬底
    case fit

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .fill: return "desk.compose.fitMode.fill"
        case .fit: return "desk.compose.fitMode.fit"
        }
    }

    public var symbolName: String {
        switch self {
        case .fill: return "arrow.up.left.and.arrow.down.right"
        case .fit: return "rectangle.inset.filled"
        }
    }
}

public enum DeskStudioCompositionTarget: String, CaseIterable, Codable, Sendable, Identifiable {
    case mat
    case monitor
    case keycap

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .mat: return "desk.product.mat"
        case .monitor: return "desk.product.monitor"
        case .keycap: return "desk.product.keycap"
        }
    }

    public var symbolName: String {
        switch self {
        case .mat: return "rectangle.bottomthird.inset.filled"
        case .monitor: return "display"
        case .keycap: return "keyboard"
        }
    }
}

// MARK: - 构图

public struct DeskStudioComposition: Equatable, Sendable, Codable {
    public var zoom: CGFloat
    public var offsetX: CGFloat
    public var offsetY: CGFloat
    public var rotationDegrees: CGFloat
    public var fitMode: DeskStudioFitMode

    public static let defaultValue = DeskStudioComposition(zoom: 1.0, offsetX: 0, offsetY: 0, rotationDegrees: 0, fitMode: .fill)

    public static let zoomRange: ClosedRange<CGFloat> = 1.0...3.0
    public static let offsetRange: ClosedRange<CGFloat> = -1.0...1.0
    public static let rotationRange: ClosedRange<CGFloat> = -180.0...180.0

    public init(
        zoom: CGFloat,
        offsetX: CGFloat,
        offsetY: CGFloat,
        rotationDegrees: CGFloat,
        fitMode: DeskStudioFitMode = .fill
    ) {
        self.zoom = zoom
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.rotationDegrees = rotationDegrees
        self.fitMode = fitMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.zoom = (try? c.decode(CGFloat.self, forKey: .zoom)) ?? 1.0
        self.offsetX = (try? c.decode(CGFloat.self, forKey: .offsetX)) ?? 0
        self.offsetY = (try? c.decode(CGFloat.self, forKey: .offsetY)) ?? 0
        self.rotationDegrees = (try? c.decode(CGFloat.self, forKey: .rotationDegrees)) ?? 0
        self.fitMode = (try? c.decode(DeskStudioFitMode.self, forKey: .fitMode)) ?? .fill
    }

    /// 损坏或越界状态回退到合法区间。
    public func clamped() -> DeskStudioComposition {
        func finite(_ v: CGFloat, _ fallback: CGFloat) -> CGFloat {
            v.isFinite ? v : fallback
        }
        return DeskStudioComposition(
            zoom: min(max(finite(zoom, 1.0), Self.zoomRange.lowerBound), Self.zoomRange.upperBound),
            offsetX: min(max(finite(offsetX, 0), Self.offsetRange.lowerBound), Self.offsetRange.upperBound),
            offsetY: min(max(finite(offsetY, 0), Self.offsetRange.lowerBound), Self.offsetRange.upperBound),
            rotationDegrees: min(max(finite(rotationDegrees, 0), Self.rotationRange.lowerBound), Self.rotationRange.upperBound),
            fitMode: fitMode
        )
    }

    public var isDefault: Bool {
        abs(zoom - 1) < 0.0001
            && abs(offsetX) < 0.0001
            && abs(offsetY) < 0.0001
            && abs(rotationDegrees) < 0.0001
            && fitMode == .fill
    }
}

// MARK: - 合成几何（归一化到 1672×941 基准）

public struct DeskStudioGeometry {
    public static let referenceWidth: CGFloat = 1672
    public static let referenceHeight: CGFloat = 941

    /// 显示器屏幕四角（左上、右上、右下、左下），基于概念稿底图测得。
    public static let monitorQuad: [CGPoint] = [
        CGPoint(x: 481, y: 107),
        CGPoint(x: 1199, y: 107),
        CGPoint(x: 1189, y: 481),
        CGPoint(x: 489, y: 481),
    ]

    /// 900×400 mm 桌垫在 1672×941 场景中的四角（左上、右上、右下、左下）。
    public static let matQuadDefault: [CGPoint] = [
        CGPoint(x: 274, y: 638),
        CGPoint(x: 1410, y: 638),
        CGPoint(x: 1578, y: 847),
        CGPoint(x: 92, y: 847),
    ]

    /// 默认显示器/桌垫四边形归一化（0…1，左上原点），供实拍照片校准的初始位置与重置使用。
    public static let defaultMonitorQuadNormalized: [CGPoint] = monitorQuad.map {
        CGPoint(x: $0.x / referenceWidth, y: $0.y / referenceHeight)
    }
    public static let defaultMatQuadNormalized: [CGPoint] = matQuadDefault.map {
        CGPoint(x: $0.x / referenceWidth, y: $0.y / referenceHeight)
    }

    /// 归一化四边形（0…1）转基准画布像素坐标。
    public static func pixelQuad(fromNormalized quad: [CGPoint], canvas: DeskStudioCanvasSize = .reference) -> [CGPoint] {
        quad.map { CGPoint(x: $0.x * canvas.width, y: $0.y * canvas.height) }
    }

    /// 校验并收敛归一化四边形：必须四点、有限值，并夹在 0…1 内。
    public static func sanitizedNormalizedQuad(_ quad: [CGPoint]) -> [CGPoint]? {
        guard quad.count == 4 else { return nil }
        var out: [CGPoint] = []
        for p in quad {
            guard p.x.isFinite, p.y.isFinite else { return nil }
            out.append(CGPoint(x: min(1, max(0, p.x)), y: min(1, max(0, p.y))))
        }
        return out
    }

    public static let monitorHotspot: CGPoint = CGPoint(x: 0.50, y: 0.31)
    public static let figurineHotspot: CGPoint = CGPoint(x: 0.233, y: 0.512)
    public static let mouseHotspot: CGPoint = CGPoint(x: 0.735, y: 0.755)
    public static let keyboardHotspot: CGPoint = CGPoint(x: 0.602, y: 0.708)

    // 资源在 1672×941 基准画布中的放置矩形（左上原点）。
    public static let keyboardRect = CGRect(x: 604, y: 641, width: 471, height: 130)
    public static let mouseRect = CGRect(x: 1150, y: 679, width: 123, height: 73)
    public static let keyboardShadowRect = CGRect(x: 566, y: 607, width: 548, height: 209)

    /// 键盘抠图资源键盘帽（keyboard_cutout.png）的基准尺寸。
    public static let keyboardCutoutReferenceSize = CGSize(width: 471, height: 130)
    /// 空格键热升华印图区域：键帽顶面 + 正面（键帽抠图坐标，左上原点，顺时针）。
    public static let spacebarPrintPolygon: [CGPoint] = [
        CGPoint(x: 116.0, y: 69.8),
        CGPoint(x: 286.2, y: 69.8),
        CGPoint(x: 288.3, y: 77.0),
        CGPoint(x: 290.5, y: 92.5),
        CGPoint(x: 110.5, y: 92.5),
        CGPoint(x: 113.6, y: 77.0),
    ]
    /// 键盘全键帽区外接矩形（keyboard_cutout.png 坐标，左上原点，覆盖全部 5 行键帽不含底壳）。
    public static let fullKeycapsRect = CGRect(x: 13, y: 11, width: 444, height: 82)
    /// 键盘全键帽区外包四边形（左上、右上、右下、左下，供全键帽聚焦环与透视参考）。
    public static let fullKeycapsPolygon: [CGPoint] = [
        CGPoint(x: 31, y: 11),
        CGPoint(x: 438, y: 11),
        CGPoint(x: 456, y: 92),
        CGPoint(x: 14, y: 92),
    ]
    public static let mouseShadowRect = CGRect(x: 1114, y: 646, width: 200, height: 152)
    /// 独立 3D 小狐狸摆件（含完整圆底座与桌面接触阴影）在 1672×941 场景中的精确放置矩形。
    public static let figurineRect = CGRect(x: 268, y: 424, width: 136, height: 154)

    /// 显示器屏幕四边形估算出的物理宽高比（用于显示器画作自适应排版，避免非 16:9 壁纸被拉伸）。
    public static func estimatedAspect(ofQuad quad: [CGPoint], fallback: CGFloat = 16.0 / 9.0) -> CGFloat {
        guard quad.count == 4 else { return fallback }
        let topW = hypot(quad[1].x - quad[0].x, quad[1].y - quad[0].y)
        let botW = hypot(quad[2].x - quad[3].x, quad[2].y - quad[3].y)
        let leftH = hypot(quad[3].x - quad[0].x, quad[3].y - quad[0].y)
        let rightH = hypot(quad[2].x - quad[1].x, quad[2].y - quad[1].y)
        let avgW = (topW + botW) / 2
        let avgH = (leftH + rightH) / 2
        guard avgW > 1, avgH > 1 else { return fallback }
        let ratio = avgW / avgH
        return min(max(ratio, 0.35), 4.5)
    }

    /// 按规格计算桌垫四边形（内置桌面，严格遵循真实使用场景与 900×400 桌面透视消失点）。
    public static func matQuad(for spec: DeskStudioMatSpec) -> [CGPoint] {
        scaledMatQuad(base: matQuadDefault, spec: spec)
    }

    /// 给定 900×400 基准桌垫物理平面（u ∈ [0, 900], v ∈ [0, 400]，单位 mm），
    /// 按真实桌面使用场景计算某规格桌垫在平面上的归一化放置矩形 (u0, v0, u1, v1)：
    /// - 900×400：全桌面居中铺满（键盘 + 鼠标完整覆盖）。
    /// - 800×300：以键鼠着桌面重心对齐，键盘与鼠标均完整落在垫内不压边。
    /// - 600×300：偏右紧凑键鼠垫，键盘偏左、鼠标偏右均完整落在垫内不压边。
    /// - ≤450 mm 小号鼠标垫（如 300×250）：摆放在键盘右侧鼠标活动区，鼠标稳居中，键盘直接放在左侧木桌上。
    public static func matPlaneNormalizedRect(for spec: DeskStudioMatSpec) -> CGRect {
        let baseW = CGFloat(DeskStudioMatSpec.defaultMM.widthMM) // 900
        let baseH = CGFloat(DeskStudioMatSpec.defaultMM.heightMM) // 400
        let w = CGFloat(spec.widthMM)
        let h = CGFloat(spec.heightMM)

        // 全尺寸或更大：直接铺满基准区域
        if w >= baseW && h >= baseH {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        // 键盘底面物理范围约 u∈[284, 618], v∈[68, 272]；鼠标约 u∈[671, 759], v∈[98, 237]。
        let u0mm: CGFloat
        let vCenterMM: CGFloat
        if spec.isMousePadOnly {
            // 小号鼠标垫：紧贴键盘右侧（留 ~14mm 安全间隙），垫在鼠标正下方且给右手留足滑动余量。
            let idealLeft: CGFloat = 632
            let maxRight: CGFloat = 946
            u0mm = min(idealLeft, max(624, maxRight - w))
            vCenterMM = 180
        } else {
            // 中型 / 紧凑键鼠垫：确保同时覆盖键盘与鼠标，不再向底边收缩导致压边悬空。
            // 900 -> center 450; 800 -> center 485; 600 -> center 545（u∈[245, 845] 完整包住键鼠 [284..759]）
            let shrink = min(1, max(0, (baseW - w) / 300.0))
            let desiredCenter = 450 + shrink * 95
            let minU0: CGFloat = 0
            let maxU0 = max(0, baseW - w)
            u0mm = min(max(desiredCenter - w / 2, minU0), maxU0)
            vCenterMM = 185
        }

        let v0mm = min(max(vCenterMM - h / 2, 0), max(0, baseH - h))
        return CGRect(
            x: u0mm / baseW,
            y: v0mm / baseH,
            width: w / baseW,
            height: h / baseH
        )
    }

    /// 以给定 900×400 基准四边形（TL/TR/BR/BL）通过单应性透视变换（Homography）映射任意规格与位置，
    /// 保证左右平移与缩放后的梯形透视边严格收敛到同一桌面消失点。
    public static func scaledMatQuad(base: [CGPoint], spec: DeskStudioMatSpec) -> [CGPoint] {
        guard base.count == 4 else { return base }
        let r = matPlaneNormalizedRect(for: spec)
        if abs(r.minX) < 1e-9 && abs(r.minY) < 1e-9 && abs(r.width - 1) < 1e-9 && abs(r.height - 1) < 1e-9 {
            return base
        }
        let uvCorners = [
            CGPoint(x: r.minX, y: r.minY),
            CGPoint(x: r.maxX, y: r.minY),
            CGPoint(x: r.maxX, y: r.maxY),
            CGPoint(x: r.minX, y: r.maxY),
        ]
        if let H = unitSquareHomography(to: base) {
            return uvCorners.map { projectPoint($0, homography: H) }
        }
        // 极端退化四边形兜底双线性插值
        return uvCorners.map { uv in
            let top = CGPoint(x: base[0].x + (base[1].x - base[0].x) * uv.x, y: base[0].y + (base[1].y - base[0].y) * uv.x)
            let bot = CGPoint(x: base[3].x + (base[2].x - base[3].x) * uv.x, y: base[3].y + (base[2].y - base[3].y) * uv.x)
            return CGPoint(x: top.x + (bot.x - top.x) * uv.y, y: top.y + (bot.y - top.y) * uv.y)
        }
    }

    /// 求将单位正方形 (0,0),(1,0),(1,1),(0,1) 映射到目标四边形 (TL,TR,BR,BL) 的 3×3 单应性矩阵（h33 = 1）。
    private static func unitSquareHomography(to q: [CGPoint]) -> [Double]? {
        guard q.count == 4 else { return nil }
        let x0 = Double(q[0].x), y0 = Double(q[0].y)
        let x1 = Double(q[1].x), y1 = Double(q[1].y)
        let x2 = Double(q[2].x), y2 = Double(q[2].y)
        let x3 = Double(q[3].x), y3 = Double(q[3].y)

        let dx1 = x1 - x2, dy1 = y1 - y2
        let dx2 = x3 - x2, dy2 = y3 - y2
        let sx = x0 - x1 + x2 - x3
        let sy = y0 - y1 + y2 - y3
        let denom = dx1 * dy2 - dx2 * dy1
        guard abs(denom) > 1e-9 else { return nil }

        let g = (sx * dy2 - sy * dx2) / denom
        let h = (dx1 * sy - dy1 * sx) / denom
        let a = x1 - x0 + g * x1
        let b = x3 - x0 + h * x3
        let c = x0
        let d = y1 - y0 + g * y1
        let e = y3 - y0 + h * y3
        let f = y0
        return [a, b, c, d, e, f, g, h, 1.0]
    }

    private static func projectPoint(_ uv: CGPoint, homography m: [Double]) -> CGPoint {
        let u = Double(uv.x), v = Double(uv.y)
        let w = m[6] * u + m[7] * v + m[8]
        guard abs(w) > 1e-9 else { return .zero }
        let x = (m[0] * u + m[1] * v + m[2]) / w
        let y = (m[3] * u + m[4] * v + m[5]) / w
        return CGPoint(x: x, y: y)
    }

    /// 归一化坐标点（0…1）转到基准像素坐标。
    public static func referencePoint(fromNormalized n: CGPoint, canvas: DeskStudioCanvasSize = .reference) -> CGPoint {
        CGPoint(x: n.x * canvas.width, y: n.y * canvas.height)
    }
}

// MARK: - 持久化状态

public struct DeskStudioState: Equatable, Sendable, Codable {
    public var selectedProduct: DeskStudioProduct
    public var matSpec: DeskStudioMatSpec
    public var keycapStyle: DeskStudioKeycapStyle
    public var ambient: DeskStudioAmbient
    public var roomTheme: DeskStudioRoomTheme
    public var composition: DeskStudioComposition
    public var monitorComposition: DeskStudioComposition
    public var keycapComposition: DeskStudioComposition
    public var sourceMode: DeskStudioSourceMode
    public var paused: Bool
    public var customScenePath: String?
    public var customPrintPath: String?
    public var viewingMode: DeskStudioViewingMode
    public var hideMat: Bool
    public var hideKeyboard: Bool
    public var hideMouse: Bool
    public var hideFigurine: Bool
    public var detailArtworkPath: String?
    public var detailArtworkTitle: String?
    /// 实拍桌面照片的显示器/桌垫四角（归一化 0…1，TL/TR/BR/BL）；nil = 使用内置默认位置。
    public var customMonitorQuad: [CGPoint]?
    public var customMatQuad: [CGPoint]?

    public static let defaultValue = DeskStudioState(
        selectedProduct: .mat,
        matSpec: .defaultMM,
        keycapStyle: .fullSet,
        ambient: .evening,
        roomTheme: .walnutDusk,
        composition: .defaultValue,
        monitorComposition: .defaultValue,
        keycapComposition: .defaultValue,
        sourceMode: .followWallpaper,
        paused: false,
        customScenePath: nil,
        customPrintPath: nil,
        viewingMode: .panorama,
        hideMat: false,
        hideKeyboard: false,
        hideMouse: false,
        hideFigurine: false,
        detailArtworkPath: nil,
        detailArtworkTitle: nil,
        customMonitorQuad: nil,
        customMatQuad: nil
    )

    public init(
        selectedProduct: DeskStudioProduct,
        matSpec: DeskStudioMatSpec,
        keycapStyle: DeskStudioKeycapStyle = .fullSet,
        ambient: DeskStudioAmbient,
        roomTheme: DeskStudioRoomTheme = .walnutDusk,
        composition: DeskStudioComposition,
        monitorComposition: DeskStudioComposition = .defaultValue,
        keycapComposition: DeskStudioComposition = .defaultValue,
        sourceMode: DeskStudioSourceMode,
        paused: Bool,
        customScenePath: String?,
        customPrintPath: String?,
        viewingMode: DeskStudioViewingMode,
        hideMat: Bool = false,
        hideKeyboard: Bool = false,
        hideMouse: Bool = false,
        hideFigurine: Bool = false,
        detailArtworkPath: String? = nil,
        detailArtworkTitle: String? = nil,
        customMonitorQuad: [CGPoint]? = nil,
        customMatQuad: [CGPoint]? = nil
    ) {
        self.selectedProduct = selectedProduct
        self.matSpec = matSpec
        self.keycapStyle = keycapStyle
        self.ambient = ambient
        self.roomTheme = roomTheme
        self.composition = composition
        self.monitorComposition = monitorComposition
        self.keycapComposition = keycapComposition
        self.sourceMode = sourceMode
        self.paused = paused
        self.customScenePath = customScenePath
        self.customPrintPath = customPrintPath
        self.viewingMode = viewingMode
        self.hideMat = hideMat
        self.hideKeyboard = hideKeyboard
        self.hideMouse = hideMouse
        self.hideFigurine = hideFigurine
        self.detailArtworkPath = detailArtworkPath
        self.detailArtworkTitle = detailArtworkTitle
        self.customMonitorQuad = customMonitorQuad
        self.customMatQuad = customMatQuad
    }

    /// 宽松解码：缺字段用默认值，越界值收敛。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = DeskStudioState.defaultValue
        self.selectedProduct = (try? c.decode(DeskStudioProduct.self, forKey: .selectedProduct)) ?? def.selectedProduct
        self.matSpec = (try? c.decode(DeskStudioMatSpec.self, forKey: .matSpec)) ?? def.matSpec
        self.keycapStyle = (try? c.decode(DeskStudioKeycapStyle.self, forKey: .keycapStyle)) ?? def.keycapStyle
        self.ambient = (try? c.decode(DeskStudioAmbient.self, forKey: .ambient)) ?? def.ambient
        self.roomTheme = (try? c.decode(DeskStudioRoomTheme.self, forKey: .roomTheme)) ?? def.roomTheme
        self.composition = ((try? c.decode(DeskStudioComposition.self, forKey: .composition)) ?? def.composition).clamped()
        self.monitorComposition = ((try? c.decode(DeskStudioComposition.self, forKey: .monitorComposition)) ?? def.monitorComposition).clamped()
        self.keycapComposition = ((try? c.decode(DeskStudioComposition.self, forKey: .keycapComposition)) ?? def.keycapComposition).clamped()
        self.sourceMode = (try? c.decode(DeskStudioSourceMode.self, forKey: .sourceMode)) ?? def.sourceMode
        self.paused = (try? c.decode(Bool.self, forKey: .paused)) ?? def.paused
        self.customScenePath = try? c.decodeIfPresent(String.self, forKey: .customScenePath)
        self.customPrintPath = try? c.decodeIfPresent(String.self, forKey: .customPrintPath)
        self.viewingMode = (try? c.decode(DeskStudioViewingMode.self, forKey: .viewingMode)) ?? def.viewingMode
        self.hideMat = (try? c.decode(Bool.self, forKey: .hideMat)) ?? def.hideMat
        self.hideKeyboard = (try? c.decode(Bool.self, forKey: .hideKeyboard)) ?? def.hideKeyboard
        self.hideMouse = (try? c.decode(Bool.self, forKey: .hideMouse)) ?? def.hideMouse
        self.hideFigurine = (try? c.decode(Bool.self, forKey: .hideFigurine)) ?? def.hideFigurine
        self.detailArtworkPath = try? c.decodeIfPresent(String.self, forKey: .detailArtworkPath)
        self.detailArtworkTitle = try? c.decodeIfPresent(String.self, forKey: .detailArtworkTitle)
        self.customMonitorQuad = (try? c.decodeIfPresent([CGPoint].self, forKey: .customMonitorQuad))
            .flatMap { DeskStudioGeometry.sanitizedNormalizedQuad($0) }
        self.customMatQuad = (try? c.decodeIfPresent([CGPoint].self, forKey: .customMatQuad))
            .flatMap { DeskStudioGeometry.sanitizedNormalizedQuad($0) }
        if selectedProduct == .monitor {
            // 坞内不能显示显示器；保持数据时允许，但 UI 落到桌垫避免停在不可控态。这里保留，由 VM 处理。
        }
        if matSpec.widthMM <= 0 || matSpec.heightMM <= 0 {
            matSpec = def.matSpec
        }
    }
}

// MARK: - 分享/导出助手

public enum DeskStudioExportKind: String, Sendable {
    case printArtwork
    case scenePreview
    case arModel
    case shareText
}

public enum DeskStudioFileNaming {
    /// 清洗成适合 macOS 文件名的片段（不含 / : 与控制字符，限长 40）。
    public static func sanitize(_ raw: String, maxLength: Int = 40) -> String {
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t").union(.controlCharacters)
        let cleaned = raw.components(separatedBy: banned).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = cleaned.split(whereSeparator: { $0 == " " }).joined(separator: " ")
        if collapsed.isEmpty { return "未命名" }
        return String(collapsed.prefix(maxLength))
    }

    /// 印刷稿文件名：桌垫印刷稿_900x400mm_海岸来信.png
    public static func printArtworkName(spec: DeskStudioMatSpec, artworkTitle: String) -> String {
        "桌垫印刷稿_\(spec.widthMM)x\(spec.heightMM)mm_\(sanitize(artworkTitle)).png"
    }

    /// 1:1 真实物理尺寸 AR 模型文件名：桌搭AR模型_900x400mm_海岸来信.usdz
    public static func arModelName(spec: DeskStudioMatSpec, artworkTitle: String) -> String {
        "桌搭AR模型_\(spec.widthMM)x\(spec.heightMM)mm_\(sanitize(artworkTitle)).usdz"
    }
}
