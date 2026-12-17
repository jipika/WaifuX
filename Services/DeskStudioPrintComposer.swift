import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - 平面桌垫排版（预览与 300 DPI 印刷稿共用）

public enum DeskStudioPrintComposer {
    /// 预览用平面桌垫画布尺寸（16:9 比例接近常见桌垫 9:4，实际按目标宽高自适应）。
    public static let previewCanvas = (width: 1800, height: 800)

    /// 按构图把画作排成任意目标画幅纹理（桌垫 / 显示器屏幕 / 键帽共用）。
    /// 支持 `.fill`（等比铺满裁剪，零拉伸）与 `.fit`（完整保留原图 + 放大压暗同图衬底，无生硬黑边）。
    public static func composeSurfaceTexture(
        artwork: CGImage,
        composition: DeskStudioComposition,
        width: Int,
        height: Int,
        includeVignette: Bool,
        includeEdgeFinish: Bool
    ) -> CGImage? {
        let w = max(1, width)
        let h = max(1, height)
        let comp = composition.clamped()
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)

        let artW = CGFloat(artwork.width)
        let artH = CGFloat(artwork.height)
        let targetW = CGFloat(w)
        let targetH = CGFloat(h)

        // 1) 底色：取画作中心区域的平均色，作为极端构图下的兜底填充。
        let avg = averageColor(of: artwork, colorSpace: colorSpace) ?? (0.05, 0.07, 0.12)
        ctx.setFillColor(red: avg.r * 0.55, green: avg.g * 0.55, blue: avg.b * 0.55, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // 近似 UIKit 坐标：y 向下，便于和 SwiftUI 构图参数保持一致。
        ctx.translateBy(x: 0, y: targetH)
        ctx.scaleBy(x: 1, y: -1)

        // 在 y-down 坐标系中正立绘制 CGImage（局部再翻回 y-up）。
        func drawUpright(_ image: CGImage, in rect: CGRect) {
            ctx.saveGState()
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
            ctx.restoreGState()
        }

        // 2) 背景衬底：将画作放大并压暗，`.fit` 完整适配模式或旋转/平移露边时自然过渡不露纯白/死黑。
        let coverScale = max(targetW / max(artW, 1), targetH / max(artH, 1))
        let containScale = min(targetW / max(artW, 1), targetH / max(artH, 1))
        let backdropScale = coverScale * 1.45
        ctx.saveGState()
        ctx.translateBy(x: targetW / 2, y: targetH / 2)
        ctx.scaleBy(x: backdropScale, y: backdropScale)
        ctx.setAlpha(comp.fitMode == .fit ? 0.36 : 0.55)
        drawUpright(artwork, in: CGRect(x: -artW / 2, y: -artH / 2, width: artW, height: artH))
        ctx.restoreGState()

        if comp.fitMode == .fit {
            // 完整适配模式下在衬底上盖一层柔和半透暗纱，让居中的完整主画面主体清晰突出。
            ctx.setFillColor(red: 0.03, green: 0.04, blue: 0.07, alpha: 0.42)
            ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        }

        // 3) 主画作：按 fitMode 选择等比基准（fill=铺满裁剪 / fit=完整适配）→ zoom → 归一化平移 → 旋转。
        let baseScale = (comp.fitMode == .fit) ? containScale : coverScale
        let effectiveScale = baseScale * comp.zoom
        ctx.saveGState()
        ctx.translateBy(
            x: targetW / 2 + comp.offsetX * targetW / 2,
            y: targetH / 2 + comp.offsetY * targetH / 2
        )
        ctx.rotate(by: comp.rotationDegrees * .pi / 180)
        ctx.scaleBy(x: effectiveScale, y: effectiveScale)
        drawUpright(artwork, in: CGRect(x: -artW / 2, y: -artH / 2, width: artW, height: artH))
        ctx.restoreGState()

        // 4) 柔和暗角，模拟布料在桌面上的光照衰减（仅桌垫开启）。
        if includeVignette {
            let nsColorSpace = CGColorSpaceCreateDeviceRGB()
            if let gradient = CGGradient(
                colorsSpace: nsColorSpace,
                colors: [
                    CGColor(red: 0, green: 0, blue: 0, alpha: 0),
                    CGColor(red: 0.02, green: 0.03, blue: 0.07, alpha: 0.22),
                ] as CFArray,
                locations: [0.55, 1.0]
            ) {
                let center = CGPoint(x: targetW / 2, y: targetH / 2)
                ctx.drawRadialGradient(
                    gradient,
                    startCenter: center,
                    startRadius: min(targetW, targetH) * 0.35,
                    endCenter: center,
                    endRadius: max(targetW, targetH) * 0.72,
                    options: [.drawsAfterEndLocation]
                )
            }
        }

        // 5) 精密锁边：内缩的深色细边 + 一道微弱高光（仅桌垫开启）。
        if includeEdgeFinish {
            let inset = max(2, targetW * 0.006)
            let radius = max(4, targetW * 0.012)
            let borderRect = CGRect(x: inset, y: inset, width: targetW - inset * 2, height: targetH - inset * 2)
            let path = CGPath(roundedRect: borderRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path)
            ctx.setStrokeColor(red: 0.04, green: 0.06, blue: 0.10, alpha: 0.55)
            ctx.setLineWidth(max(1, targetW * 0.0022))
            ctx.strokePath()

            let innerRect = borderRect.insetBy(dx: max(1, targetW * 0.003), dy: max(1, targetW * 0.003))
            let innerPath = CGPath(roundedRect: innerRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(innerPath)
            ctx.setStrokeColor(red: 0.80, green: 0.90, blue: 1.0, alpha: 0.22)
            ctx.setLineWidth(max(1, targetW * 0.0012))
            ctx.strokePath()
        }

        return ctx.makeImage()
    }

    /// 按构图把画作排成平面桌垫纹理。始终输出不透明像素（四角以放大模糊底图填充，避免旋转/缩放露白）。
    public static func flatMatTexture(
        artwork: CGImage,
        composition: DeskStudioComposition,
        width: Int,
        height: Int,
        includeEdgeFinish: Bool = true
    ) -> CGImage? {
        composeSurfaceTexture(
            artwork: artwork,
            composition: composition,
            width: width,
            height: height,
            includeVignette: true,
            includeEdgeFinish: includeEdgeFinish
        )
    }

    /// 显示器屏幕自适应画面（按屏幕真实宽高比等比排版，防止竖图/带鱼屏/方图被透视硬拉伸）。
    public static func monitorScreenTexture(
        artwork: CGImage,
        composition: DeskStudioComposition = .defaultValue,
        width: Int = 1280,
        height: Int = 670
    ) -> CGImage? {
        composeSurfaceTexture(
            artwork: artwork,
            composition: composition,
            width: width,
            height: height,
            includeVignette: false,
            includeEdgeFinish: false
        )
    }

    /// 带圆角的透明边平面桌垫（用于场景透视贴图，边角露出木桌）。
    public static func flatMatForScene(
        artwork: CGImage,
        composition: DeskStudioComposition,
        width: Int = 1200,
        height: Int = 534
    ) -> CGImage? {
        // 先画不透明平面，再加圆角遮罩裁出透明角。
        guard let flat = flatMatTexture(artwork: artwork, composition: composition, width: width, height: height) else { return nil }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return flat }
        let radius = CGFloat(width) * 0.024
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.clip()
        ctx.draw(flat, in: rect)
        return ctx.makeImage() ?? flat
    }

    // MARK: - 键帽热升华印图（全键帽 / 空格键）

    /// 按指定定制规格给键盘抠图印上当前画作：`.fullSet` 全套 67 键热升华，`.spacebar` 单空格键热升华。
    public static func applyKeycapPrint(
        keyboard: CGImage,
        artwork: CGImage,
        style: DeskStudioKeycapStyle,
        composition: DeskStudioComposition = .defaultValue,
        keycapsMask: CGImage? = nil,
        keycapsShading: CGImage? = nil
    ) -> CGImage? {
        switch style {
        case .fullSet:
            return applyFullKeycapPrint(
                keyboard: keyboard,
                artwork: artwork,
                composition: composition,
                keycapsMask: keycapsMask,
                keycapsShading: keycapsShading
            ) ?? applySpacebarPrint(keyboard: keyboard, artwork: artwork, composition: composition)
        case .spacebar:
            return applySpacebarPrint(keyboard: keyboard, artwork: artwork, composition: composition)
        }
    }

    /// 全套键帽热升华印图：利用高精度 67 键遮罩（排除深色外壳与键缝）和去固有色归一化 3D 光照图，
    /// 将画作按用户构图无变形铺满全部 5 行键帽，保留每颗键帽的顶面高光、正面斜面与黑色键缝。
    public static func applyFullKeycapPrint(
        keyboard: CGImage,
        artwork: CGImage,
        composition: DeskStudioComposition = .defaultValue,
        keycapsMask: CGImage? = nil,
        keycapsShading: CGImage? = nil
    ) -> CGImage? {
        let width = keyboard.width
        let height = keyboard.height
        guard width > 0, height > 0, artwork.width > 0, artwork.height > 0 else { return nil }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let resolvedMask: CGImage? = keycapsMask ?? DeskStudioAssets.url(forResource: "keyboard_keycaps_mask.png").flatMap { DeskStudioAssets.loadCGImage(at: $0) }
        let resolvedShading: CGImage? = keycapsShading ?? DeskStudioAssets.url(forResource: "keyboard_keycaps_shading.png").flatMap { DeskStudioAssets.loadCGImage(at: $0) }
        guard let maskImg = resolvedMask, let shadingImg = resolvedShading else { return nil }

        guard var pixels = rgbaBytes(of: keyboard, width: width, height: height, colorSpace: colorSpace),
              let maskRGBA = rgbaBytes(of: maskImg, width: width, height: height, colorSpace: colorSpace),
              let shadeRGBA = rgbaBytes(of: shadingImg, width: width, height: height, colorSpace: colorSpace)
        else { return nil }

        // 按键盘实际尺寸缩放全键帽区外接框，并用统一的无变形排版器生成印花画布。
        let sx = CGFloat(width) / DeskStudioGeometry.keyboardCutoutReferenceSize.width
        let sy = CGFloat(height) / DeskStudioGeometry.keyboardCutoutReferenceSize.height
        let refRect = DeskStudioGeometry.fullKeycapsRect
        let x0 = max(0, Int(floor(refRect.minX * sx)))
        let y0 = max(0, Int(floor(refRect.minY * sy)))
        let x1 = min(width, Int(ceil(refRect.maxX * sx)))
        let y1 = min(height, Int(ceil(refRect.maxY * sy)))
        let tileW = x1 - x0
        let tileH = y1 - y0
        guard tileW > 0, tileH > 0 else { return nil }

        guard let composedArt = composeSurfaceTexture(
            artwork: artwork,
            composition: composition,
            width: tileW,
            height: tileH,
            includeVignette: false,
            includeEdgeFinish: false
        ), let tile = rgbaBytes(of: composedArt, width: tileW, height: tileH, colorSpace: colorSpace)
        else { return nil }

        for ty in 0..<tileH {
            let y = y0 + ty
            for tx in 0..<tileW {
                let x = x0 + tx
                let di = (y * width + x) * 4
                let cov = Double(maskRGBA[di]) / 255.0
                if cov <= 0.004 { continue }
                // shadingImg 编码 0..255 -> 0.0..1.5（顶面 ~1.05，正面 ~0.56，折边高光 ~1.18，底缝 ~0.30）
                let shade = max(0.18, min(1.38, Double(shadeRGBA[di]) / 255.0 * 1.5))
                let ti = (ty * tileW + tx) * 4
                for c in 0..<3 {
                    let dst = Double(pixels[di + c])
                    let src = min(255.0, max(0.0, Double(tile[ti + c]) * shade))
                    pixels[di + c] = UInt8(min(255.0, max(0.0, dst * (1.0 - cov) + src * cov)).rounded())
                }
            }
        }

        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// 把画作按自适应构图印到键盘抠图资源的空格键上（顶面 + 正面），并按原键帽明暗逐行着色，
    /// 生成可直接放进合成器的键盘图层。键盘其它区域与透明通道保持不变；`artwork` 变化时重新调用即可。
    public static func applySpacebarPrint(
        keyboard: CGImage,
        artwork: CGImage,
        composition: DeskStudioComposition = .defaultValue
    ) -> CGImage? {
        let width = keyboard.width
        let height = keyboard.height
        guard width > 0, height > 0, artwork.width > 0, artwork.height > 0 else { return nil }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        // 1) 键盘抠图解码为 RGBA8。
        guard var pixels = rgbaBytes(of: keyboard, width: width, height: height, colorSpace: colorSpace) else { return nil }

        // 2) 多边形按实际键盘图尺寸缩放，求外接框。
        let sx = CGFloat(width) / DeskStudioGeometry.keyboardCutoutReferenceSize.width
        let sy = CGFloat(height) / DeskStudioGeometry.keyboardCutoutReferenceSize.height
        let polygon = DeskStudioGeometry.spacebarPrintPolygon.map { CGPoint(x: $0.x * sx, y: $0.y * sy) }
        guard let first = polygon.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in polygon {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let x0 = max(0, Int(floor(minX)))
        let x1 = min(width, Int(ceil(maxX)))
        let y0 = max(0, Int(floor(minY)))
        let y1 = min(height, Int(ceil(maxY)))
        let tileW = x1 - x0
        let tileH = y1 - y0
        guard tileW > 0, tileH > 0 else { return nil }

        // 3) 画作按用户构图与自适应比例排版到空格键印图区像素尺寸。
        guard let composed = composeSurfaceTexture(
            artwork: artwork,
            composition: composition,
            width: tileW,
            height: tileH,
            includeVignette: false,
            includeEdgeFinish: false
        ), var tile = rgbaBytes(of: composed, width: tileW, height: tileH, colorSpace: colorSpace)
        else { return nil }

        // 4) 逐行明暗：取原键帽在空格键中段的平均亮度（顶面较亮、正面较暗、底边阴影最深），
        //    用同一行系数给印花着色，贴合键帽原本的光照与曲面。
        let sampleX0 = min(tileW - 1, max(0, Int(minX - CGFloat(x0)) + min(24, tileW / 4)))
        let sampleX1 = max(sampleX0 + 1, min(tileW, Int(maxX - CGFloat(x0)) - min(24, tileW / 4)))
        var rowFactor = [Double](repeating: 1.0, count: tileH)
        for ty in 0..<tileH {
            let y = y0 + ty
            var sum = 0.0
            var count = 0
            for tx in sampleX0..<sampleX1 {
                let x = x0 + tx
                let i = (y * width + x) * 4
                sum += (Double(pixels[i]) + Double(pixels[i + 1]) + Double(pixels[i + 2])) / 3.0
                count += 1
            }
            let mean = count > 0 ? sum / Double(count) : 130.0
            rowFactor[ty] = min(1.12, max(0.24, mean / 130.0))
        }
        for ty in 0..<tileH {
            let f = rowFactor[ty]
            for tx in 0..<tileW {
                let i = (ty * tileW + tx) * 4
                for c in 0..<3 {
                    tile[i + c] = UInt8(min(255.0, max(0.0, Double(tile[i + c]) * f)).rounded())
                }
            }
        }

        // 5) 4×4 超采样覆盖率，把印花按多边形边缘抗锯齿地叠到键盘像素上。
        func isInside(_ px: CGFloat, _ py: CGFloat) -> Bool {
            var inside = false
            var j = polygon.count - 1
            for i in 0..<polygon.count {
                let a = polygon[i], b = polygon[j]
                if (a.y > py) != (b.y > py) {
                    let crossX = (b.x - a.x) * (py - a.y) / (b.y - a.y) + a.x
                    if px < crossX { inside.toggle() }
                }
                j = i
            }
            return inside
        }
        let sub = 4
        for ty in 0..<tileH {
            let y = y0 + ty
            for tx in 0..<tileW {
                let x = x0 + tx
                var hits = 0
                for syi in 0..<sub {
                    for sxi in 0..<sub {
                        let px = CGFloat(x) + (CGFloat(sxi) + 0.5) / CGFloat(sub)
                        let py = CGFloat(y) + (CGFloat(syi) + 0.5) / CGFloat(sub)
                        if isInside(px, py) { hits += 1 }
                    }
                }
                guard hits > 0 else { continue }
                let cov = Double(hits) / Double(sub * sub)
                let di = (y * width + x) * 4
                let ti = (ty * tileW + tx) * 4
                for c in 0..<3 {
                    let dst = Double(pixels[di + c])
                    let src = Double(tile[ti + c])
                    pixels[di + c] = UInt8(min(255.0, max(0.0, dst * (1 - cov) + src * cov)).rounded())
                }
            }
        }

        // 6) 回写为 premultipliedLast CGImage（保留键盘原 alpha）。
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// 将 CGImage 画进 RGBA8 缓冲区（premultipliedLast，sRGB）。
    private static func rgbaBytes(of image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.setShouldAntialias(true)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes : nil
    }

    /// 平均色（采样低分辨率缩略图）。
    static func averageColor(of image: CGImage, colorSpace: CGColorSpace) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        let size = 8
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        guard let ctx = CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        var r = 0.0, g = 0.0, b = 0.0, n = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Double(pixels[i + 3]) / 255.0
            if a <= 0.01 { continue }
            r += Double(pixels[i]) / 255.0 / a
            g += Double(pixels[i + 1]) / 255.0 / a
            b += Double(pixels[i + 2]) / 255.0 / a
            n += 1
        }
        guard n > 0 else { return nil }
        return (r / n, g / n, b / n)
    }

    /// 把 CGImage 编码为 PNG，支持写入 DPI 元数据。
    public static func writePNG(image: CGImage, dpi: Double?, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw DeskStudioExportError.encodingFailed
        }
        var properties: [CFString: Any] = [:]
        if let dpi {
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        CGImageDestinationAddImage(dest, image, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw DeskStudioExportError.encodingFailed
        }
    }

    /// 渲染 300 DPI 印刷稿（自动按规格封顶像素）。
    public static func renderPrintArtwork(
        artwork: CGImage,
        composition: DeskStudioComposition,
        spec: DeskStudioMatSpec
    ) -> (image: CGImage, pixelWidth: Int, pixelHeight: Int, effectiveDPI: Double)? {
        let px = spec.printPixels
        guard let img = flatMatTexture(
            artwork: artwork,
            composition: composition,
            width: px.width,
            height: px.height,
            includeEdgeFinish: true
        ) else { return nil }
        return (img, px.width, px.height, px.dpi)
    }
}

public enum DeskStudioExportError: LocalizedError {
    case encodingFailed
    case decodeFailed
    case invalidImage
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .encodingFailed: return "PNG 编码失败"
        case .decodeFailed: return "图片解码失败"
        case .invalidImage: return "不是有效的图片文件"
        case .cancelled: return "已取消"
        }
    }
}
