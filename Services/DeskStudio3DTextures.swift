import Foundation
import CoreGraphics

// MARK: - 3D 桌搭工坊程序化 PBR 纹理与 IBL 环境贴图生成
//
// 纯 CoreGraphics 离线生成，零外部大纹理依赖，支持内存缓存，
// 为 SceneKit PBR 材质提供真实胡桃木纹、暗夜石板、浅橡木、布纹微法线、锁边以及 Studio IBL 光照。

public struct DeskStudioDeskSurfaceMaps: Sendable {
    public let diffuse: CGImage
    public let roughness: CGImage
    public let normal: CGImage
}

public enum DeskStudio3DTextures {
    private final class CacheBox: @unchecked Sendable {
        let lock = NSLock()
        var deskMaps: [DeskStudioRoomTheme: DeskStudioDeskSurfaceMaps] = [:]
        var envMaps: [String: CGImage] = [:]
        var fabricNormal: CGImage?
        var stitchedEdge: CGImage?
    }

    private static let cache = CacheBox()

    /// 生成或复用指定样板间主题的桌面 PBR 三贴图（diffuse / roughness / normal）。
    public static func deskSurfaceMaps(for theme: DeskStudioRoomTheme) -> DeskStudioDeskSurfaceMaps {
        cache.lock.lock()
        if let existing = cache.deskMaps[theme] {
            cache.lock.unlock()
            return existing
        }
        cache.lock.unlock()

        let generated = buildDeskSurfaceMaps(for: theme)
        cache.lock.lock()
        cache.deskMaps[theme] = generated
        cache.lock.unlock()
        return generated
    }

    /// 生成或复用等距柱状投影 Studio IBL 环境光贴图（512×256），驱动 PBR 金属/玻璃/缎面反光。
    public static func environmentMap(for theme: DeskStudioRoomTheme, ambient: DeskStudioAmbient) -> CGImage {
        let key = "\(theme.rawValue)|\(ambient.rawValue)"
        cache.lock.lock()
        if let existing = cache.envMaps[key] {
            cache.lock.unlock()
            return existing
        }
        cache.lock.unlock()

        let generated = buildEnvironmentMap(for: theme, ambient: ambient)
        cache.lock.lock()
        cache.envMaps[key] = generated
        cache.lock.unlock()
        return generated
    }

    /// 桌垫顶面细密编织布纹法线图（平铺后在低角度掠射光下呈现真实布面质感）。
    public static func matFabricNormalMap() -> CGImage {
        cache.lock.lock()
        if let existing = cache.fabricNormal {
            cache.lock.unlock()
            return existing
        }
        cache.lock.unlock()

        let generated = buildFabricNormalMap()
        cache.lock.lock()
        cache.fabricNormal = generated
        cache.lock.unlock()
        return generated
    }

    /// 桌垫 4mm 侧边精密锁边漫反射纹理。
    public static func matStitchedEdgeTexture() -> CGImage {
        cache.lock.lock()
        if let existing = cache.stitchedEdge {
            cache.lock.unlock()
            return existing
        }
        cache.lock.unlock()

        let generated = buildStitchedEdgeTexture()
        cache.lock.lock()
        cache.stitchedEdge = generated
        cache.lock.unlock()
        return generated
    }

    /// 提取画作主色（饱和度略提亮，供显示器屏幕向桌面投射真实色彩环境补光）。
    public static func dominantScreenGlowColor(of image: CGImage) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let size = 24
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return (0.65, 0.78, 1.0)
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let raw = ctx.data else { return (0.65, 0.78, 1.0) }
        let ptr = raw.bindMemory(to: UInt8.self, capacity: size * size * 4)
        var rSum: Double = 0
        var gSum: Double = 0
        var bSum: Double = 0
        var weightSum: Double = 0
        for i in 0..<(size * size) {
            let r = Double(ptr[i * 4]) / 255.0
            let g = Double(ptr[i * 4 + 1]) / 255.0
            let b = Double(ptr[i * 4 + 2]) / 255.0
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            // 偏重中高亮度与有色彩区域，避免暗部把屏幕光拉黑
            let w = 0.25 + (maxC - minC) * 1.4 + maxC * 0.5
            rSum += r * w
            gSum += g * w
            bSum += b * w
            weightSum += w
        }
        guard weightSum > 0 else { return (0.65, 0.78, 1.0) }
        let r = min(1.0, max(0.28, (rSum / weightSum) * 1.15))
        let g = min(1.0, max(0.28, (gSum / weightSum) * 1.15))
        let b = min(1.0, max(0.28, (bSum / weightSum) * 1.15))
        return (CGFloat(r), CGFloat(g), CGFloat(b))
    }

    // MARK: - 内部生成器

    @inline(__always)
    private static func hash2(_ x: Int, _ y: Int) -> Double {
        var n = x &* 374761393 &+ y &* 668265263
        n = (n ^ (n >> 13)) &* 1274126177
        return Double((n ^ (n >> 16)) & 0x7fffffff) / Double(0x7fffffff)
    }

    @inline(__always)
    private static func valueNoise(_ x: Double, _ y: Double) -> Double {
        let xi = Int(floor(x))
        let yi = Int(floor(y))
        let xf = x - Double(xi)
        let yf = y - Double(yi)
        let u = xf * xf * (3 - 2 * xf)
        let v = yf * yf * (3 - 2 * yf)
        let a = hash2(xi, yi)
        let b = hash2(xi + 1, yi)
        let c = hash2(xi, yi + 1)
        let d = hash2(xi + 1, yi + 1)
        let x1 = a + (b - a) * u
        let x2 = c + (d - c) * u
        return x1 + (x2 - x1) * v
    }

    @inline(__always)
    private static func fbm(_ x: Double, _ y: Double, octaves: Int = 4) -> Double {
        var value = 0.0
        var amp = 0.5
        var freq = 1.0
        for _ in 0..<octaves {
            value += amp * valueNoise(x * freq, y * freq)
            freq *= 2.02
            amp *= 0.5
        }
        return value
    }

    private static func makeRGBAImage(width: Int, height: Int, bytes: [UInt8]) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let img = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return ctx.makeImage()!
        }
        return img
    }

    private static func buildDeskSurfaceMaps(for theme: DeskStudioRoomTheme) -> DeskStudioDeskSurfaceMaps {
        let w = 512
        let h = 256
        var diff = [UInt8](repeating: 255, count: w * h * 4)
        var rough = [UInt8](repeating: 255, count: w * h * 4)
        var heightField = [Double](repeating: 0, count: w * h)

        for y in 0..<h {
            let ny = Double(y) / Double(h)
            // 模拟拼接实木宽板（4 块宽木板自然色差）
            let plankIndex = Int(ny * 4.0)
            let plankEdgeDist = abs((ny * 4.0) - round(ny * 4.0))
            let seam = plankEdgeDist < 0.012 ? 0.86 : 1.0
            let plankShift = (hash2(plankIndex, 17) - 0.5) * 0.09

            for x in 0..<w {
                let nx = Double(x) / Double(w)
                let idx = (y * w + x) * 4

                let grain: Double
                let micro: Double
                let r: Double
                let g: Double
                let b: Double
                let roughVal: Double

                switch theme {
                case .walnutDusk:
                    // 真实北美胡桃木：长向柔和木纹 + 细微导管毛孔
                    let warp = fbm(nx * 3.5 + Double(plankIndex) * 2.1, ny * 6.0, octaves: 4)
                    let ring = sin((ny * 28.0 + warp * 5.2 + nx * 1.4) * Double.pi)
                    let fineFiber = fbm(nx * 24.0, ny * 110.0, octaves: 3)
                    let pore = valueNoise(nx * 90.0, ny * 260.0)
                    grain = (ring * 0.5 + 0.5) * 0.55 + fineFiber * 0.45
                    micro = pore
                    let tone = (0.76 + grain * 0.34 + plankShift) * seam - (pore > 0.84 ? 0.07 : 0.0)
                    r = min(1, max(0, 0.255 * tone))
                    g = min(1, max(0, 0.168 * tone))
                    b = min(1, max(0, 0.114 * tone))
                    roughVal = min(0.85, max(0.35, 0.46 + (1.0 - grain) * 0.18 + (pore > 0.84 ? 0.12 : 0)))
                case .midnightCyber:
                    // 暗夜微磨砂深灰石板/碳黑涂装桌面
                    let n1 = fbm(nx * 8.0, ny * 8.0, octaves: 4)
                    let brushed = fbm(nx * 4.0, ny * 90.0, octaves: 2)
                    grain = n1 * 0.65 + brushed * 0.35
                    micro = valueNoise(nx * 120.0, ny * 120.0)
                    let base = 0.092 + grain * 0.032 + (micro - 0.5) * 0.012
                    r = base * 0.94
                    g = base * 0.98
                    b = base * 1.08
                    roughVal = min(0.75, max(0.32, 0.44 + (1.0 - grain) * 0.14))
                case .minimalistDaylight:
                    // 北欧浅白橡木：清爽淡米色细木纹
                    let warp = fbm(nx * 3.0 + Double(plankIndex) * 1.7, ny * 5.0, octaves: 3)
                    let ring = sin((ny * 24.0 + warp * 4.0 + nx * 1.1) * Double.pi)
                    let fineFiber = fbm(nx * 20.0, ny * 95.0, octaves: 3)
                    grain = (ring * 0.5 + 0.5) * 0.42 + fineFiber * 0.58
                    micro = valueNoise(nx * 80.0, ny * 200.0)
                    let tone = (0.90 + grain * 0.12 + plankShift * 0.45) * (plankEdgeDist < 0.008 ? 0.94 : 1.0)
                    r = min(1, max(0, 0.80 * tone))
                    g = min(1, max(0, 0.74 * tone))
                    b = min(1, max(0, 0.65 * tone))
                    roughVal = min(0.85, max(0.45, 0.56 + (1.0 - grain) * 0.14))
                }

                heightField[y * w + x] = grain * 0.7 + micro * 0.3
                diff[idx] = UInt8(min(255, max(0, Int((r * 255).rounded()))))
                diff[idx + 1] = UInt8(min(255, max(0, Int((g * 255).rounded()))))
                diff[idx + 2] = UInt8(min(255, max(0, Int((b * 255).rounded()))))
                diff[idx + 3] = 255

                let rv = UInt8(min(255, max(0, Int((roughVal * 255).rounded()))))
                rough[idx] = rv
                rough[idx + 1] = rv
                rough[idx + 2] = rv
                rough[idx + 3] = 255
            }
        }

        // 从高度场生成细微切线空间法线图
        var normal = [UInt8](repeating: 255, count: w * h * 4)
        let strength: Double = theme == .midnightCyber ? 0.55 : 0.85
        for y in 0..<h {
            let ym = (y - 1 + h) % h
            let yp = (y + 1) % h
            for x in 0..<w {
                let xm = (x - 1 + w) % w
                let xp = (x + 1) % w
                let dx = (heightField[y * w + xp] - heightField[y * w + xm]) * strength
                let dy = (heightField[yp * w + x] - heightField[ym * w + x]) * strength
                let nx = -dx
                let ny = -dy
                let nz = 1.0
                let len = sqrt(nx * nx + ny * ny + nz * nz)
                let idx = (y * w + x) * 4
                normal[idx] = UInt8(min(255, max(0, Int(((nx / len) * 0.5 + 0.5) * 255))))
                normal[idx + 1] = UInt8(min(255, max(0, Int(((ny / len) * 0.5 + 0.5) * 255))))
                normal[idx + 2] = UInt8(min(255, max(0, Int(((nz / len) * 0.5 + 0.5) * 255))))
                normal[idx + 3] = 255
            }
        }

        return DeskStudioDeskSurfaceMaps(
            diffuse: makeRGBAImage(width: w, height: h, bytes: diff),
            roughness: makeRGBAImage(width: w, height: h, bytes: rough),
            normal: makeRGBAImage(width: w, height: h, bytes: normal)
        )
    }

    private static func buildEnvironmentMap(for theme: DeskStudioRoomTheme, ambient: DeskStudioAmbient) -> CGImage {
        let w = 256
        let h = 128
        var bytes = [UInt8](repeating: 255, count: w * h * 4)

        let isNight = ambient == .night
        for y in 0..<h {
            let v = Double(y) / Double(h - 1) // 0=天顶, 0.5=地平线, 1=地面
            let elev = (0.5 - v) * Double.pi  // +pi/2 .. -pi/2
            for x in 0..<w {
                let u = Double(x) / Double(w - 1) // 0..1 经度
                let azim = (u - 0.5) * 2.0 * Double.pi

                var r: Double
                var g: Double
                var b: Double

                switch theme {
                case .walnutDusk:
                    if elev >= 0 {
                        let t = min(1, elev / (Double.pi * 0.5))
                        r = isNight ? (0.07 + 0.05 * t) : (0.18 + 0.14 * t)
                        g = isNight ? (0.08 + 0.07 * t) : (0.20 + 0.18 * t)
                        b = isNight ? (0.13 + 0.10 * t) : (0.30 + 0.24 * t)
                    } else {
                        r = isNight ? 0.05 : 0.12
                        g = isNight ? 0.04 : 0.09
                        b = isNight ? 0.04 : 0.07
                    }
                    // 左侧暖色台灯高光斑 + 右侧窗外暮蓝柔光斑
                    let lampDist = hypot(azim + 1.15, elev - 0.35)
                    let lampGlow = exp(-lampDist * lampDist * 5.0) * (isNight ? 0.95 : 0.80)
                    r += lampGlow * 1.0
                    g += lampGlow * 0.68
                    b += lampGlow * 0.34

                    let winDist = hypot(azim - 1.25, elev - 0.25)
                    let winGlow = exp(-winDist * winDist * 2.8) * (isNight ? 0.25 : 0.65)
                    r += winGlow * 0.48
                    g += winGlow * 0.68
                    b += winGlow * 1.0

                case .midnightCyber:
                    let t = max(0, elev / (Double.pi * 0.5))
                    r = 0.05 + 0.05 * t
                    g = 0.06 + 0.08 * t
                    b = 0.11 + 0.13 * t
                    // 左青右紫赛博柔光带
                    let cyanDist = hypot(azim + 1.1, elev - 0.30)
                    let cyanGlow = exp(-cyanDist * cyanDist * 3.5) * (isNight ? 0.72 : 0.58)
                    r += cyanGlow * 0.20
                    g += cyanGlow * 0.78
                    b += cyanGlow * 1.0

                    let magDist = hypot(azim - 1.15, elev - 0.25)
                    let magGlow = exp(-magDist * magDist * 3.5) * (isNight ? 0.62 : 0.48)
                    r += magGlow * 0.85
                    g += magGlow * 0.30
                    b += magGlow * 0.95

                case .minimalistDaylight:
                    let scale = isNight ? 0.45 : 1.0
                    if elev >= 0 {
                        let t = min(1, elev / (Double.pi * 0.5))
                        r = (0.58 + 0.26 * t) * scale
                        g = (0.60 + 0.26 * t) * scale
                        b = (0.64 + 0.26 * t) * scale
                    } else {
                        r = 0.32 * scale
                        g = 0.30 * scale
                        b = 0.28 * scale
                    }
                    let softbox = exp(-pow(elev - 0.95, 2) * 4.0) * 0.35 * scale
                    r += softbox
                    g += softbox
                    b += softbox
                }

                // 顶部柔和棚灯带，给铝材和亚克力边缘留出干净高光
                let rim = exp(-pow(elev - 0.85, 2) * 9.0) * (isNight ? 0.18 : 0.28)
                r += rim
                g += rim
                b += rim

                let idx = (y * w + x) * 4
                bytes[idx] = UInt8(min(255, max(0, Int((r * 255).rounded()))))
                bytes[idx + 1] = UInt8(min(255, max(0, Int((g * 255).rounded()))))
                bytes[idx + 2] = UInt8(min(255, max(0, Int((b * 255).rounded()))))
                bytes[idx + 3] = 255
            }
        }
        return makeRGBAImage(width: w, height: h, bytes: bytes)
    }

    private static func buildFabricNormalMap() -> CGImage {
        let size = 64
        var bytes = [UInt8](repeating: 255, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let u = Double(x) / Double(size) * 2.0 * Double.pi * 8.0
                let v = Double(y) / Double(size) * 2.0 * Double.pi * 8.0
                // 细密十字佳绩布织纹
                let nx = cos(u) * sin(v) * 0.16
                let ny = sin(u) * cos(v) * 0.16
                let nz = 1.0
                let len = sqrt(nx * nx + ny * ny + nz * nz)
                let idx = (y * size + x) * 4
                bytes[idx] = UInt8(min(255, max(0, Int(((nx / len) * 0.5 + 0.5) * 255))))
                bytes[idx + 1] = UInt8(min(255, max(0, Int(((ny / len) * 0.5 + 0.5) * 255))))
                bytes[idx + 2] = UInt8(min(255, max(0, Int(((nz / len) * 0.5 + 0.5) * 255))))
                bytes[idx + 3] = 255
            }
        }
        return makeRGBAImage(width: size, height: size, bytes: bytes)
    }

    private static func buildStitchedEdgeTexture() -> CGImage {
        let w = 128
        let h = 32
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                // 斜向锁边线迹纹理
                let phase = (Double(x) * 0.55 + Double(y) * 0.45)
                let stitch = (sin(phase) * 0.5 + 0.5)
                let edgeHighlight = (y < 5 || y > h - 6) ? 1.15 : 0.92
                let v = (0.095 + stitch * 0.075) * edgeHighlight
                let idx = (y * w + x) * 4
                bytes[idx] = UInt8(min(255, max(0, Int((v * 0.95 * 255).rounded()))))
                bytes[idx + 1] = UInt8(min(255, max(0, Int((v * 0.98 * 255).rounded()))))
                bytes[idx + 2] = UInt8(min(255, max(0, Int((v * 1.08 * 255).rounded()))))
                bytes[idx + 3] = 255
            }
        }
        return makeRGBAImage(width: w, height: h, bytes: bytes)
    }
}
