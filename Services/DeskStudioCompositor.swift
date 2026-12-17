import Foundation
import CoreGraphics
import CoreImage
import ImageIO

// MARK: - 场景合成器（CoreImage 透视贴合）

public struct DeskStudioRenderRequest: Sendable {
    public var scene: CGImage
    public var artwork: CGImage
    public var matTexture: CGImage
    public var matQuad: [CGPoint]
    /// 显示器屏幕四边形（基准画布像素坐标，TL/TR/BR/BL）；实拍照片校准后由调用方传入。
    public var monitorQuad: [CGPoint]
    /// 显示器画作自适应构图（默认 `.fill` 等比铺满，防止非 16:9 壁纸被透视硬拉伸）。
    public var monitorComposition: DeskStudioComposition
    public var ambient: DeskStudioAmbient
    public var figurine: CGImage?
    public var keyboard: CGImage?
    public var mouse: CGImage?
    public var keyboardShadow: CGImage?
    public var mouseShadow: CGImage?
    /// 摆件/键盘/鼠标在基准 1672×941 场景中的左上角与尺寸（由资源实际裁剪范围确定）。
    public var figurineRect: CGRect
    public var keyboardRect: CGRect
    public var mouseRect: CGRect
    public var keyboardShadowRect: CGRect
    public var mouseShadowRect: CGRect
    public var canvas: DeskStudioCanvasSize

    public init(
        scene: CGImage,
        artwork: CGImage,
        matTexture: CGImage,
        matQuad: [CGPoint],
        monitorQuad: [CGPoint]? = nil,
        monitorComposition: DeskStudioComposition = .defaultValue,
        ambient: DeskStudioAmbient = .evening,
        figurine: CGImage? = nil,
        keyboard: CGImage? = nil,
        mouse: CGImage? = nil,
        keyboardShadow: CGImage? = nil,
        mouseShadow: CGImage? = nil,
        figurineRect: CGRect = DeskStudioGeometry.figurineRect,
        keyboardRect: CGRect = DeskStudioGeometry.keyboardRect,
        mouseRect: CGRect = DeskStudioGeometry.mouseRect,
        keyboardShadowRect: CGRect = DeskStudioGeometry.keyboardShadowRect,
        mouseShadowRect: CGRect = DeskStudioGeometry.mouseShadowRect,
        canvas: DeskStudioCanvasSize = .reference
    ) {
        self.scene = scene
        self.artwork = artwork
        self.matTexture = matTexture
        self.matQuad = matQuad
        self.monitorQuad = monitorQuad ?? DeskStudioGeometry.monitorQuad
        self.monitorComposition = monitorComposition
        self.ambient = ambient
        self.figurine = figurine
        self.keyboard = keyboard
        self.mouse = mouse
        self.keyboardShadow = keyboardShadow
        self.mouseShadow = mouseShadow
        self.figurineRect = figurineRect
        self.keyboardRect = keyboardRect
        self.mouseRect = mouseRect
        self.keyboardShadowRect = keyboardShadowRect
        self.mouseShadowRect = mouseShadowRect
        self.canvas = canvas
    }
}

public enum DeskStudioCompositor {
    /// 共享 CIContext（无状态、线程安全）。
    private static let ciContext: CIContext = {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: colorSpace,
            .outputColorSpace: colorSpace,
            .cacheIntermediates: false,
        ])
    }()

    public static func render(_ request: DeskStudioRenderRequest) -> CGImage? {
        let canvasSize = request.canvas
        let canvasRect = CGRect(x: 0, y: 0, width: canvasSize.width, height: canvasSize.height)

        // 场景不是 1672×941（用户实拍桌面照片）：按 aspect-fill 等比放大并居中裁切到基准画布，
        // 不拉伸变形；超出画布的部分由画布裁剪。
        var base = CIImage(cgImage: request.scene)
        let sceneExtent = base.extent
        if abs(sceneExtent.width - canvasSize.width) > 0.5 || abs(sceneExtent.height - canvasSize.height) > 0.5 {
            let scale = max(canvasSize.width / max(sceneExtent.width, 1), canvasSize.height / max(sceneExtent.height, 1))
            let scaledW = sceneExtent.width * scale
            let scaledH = sceneExtent.height * scale
            base = base
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(
                    translationX: (canvasSize.width - scaledW) / 2,
                    y: (canvasSize.height - scaledH) / 2
                ))
        }

        var output = base.cropped(to: canvasRect)

        // 通用辅助：把顶部原点坐标矩形里的抠图叠回主输出画布。
        func overlay(_ image: CGImage?, in topLeftRect: CGRect) {
            guard let image else { return }
            let ci = CIImage(cgImage: image)
            let ciRect = CGRect(
                x: topLeftRect.origin.x,
                y: canvasSize.height - topLeftRect.origin.y - topLeftRect.size.height,
                width: topLeftRect.size.width,
                height: topLeftRect.size.height
            )
            let scaled = ci.transformed(by: CGAffineTransform(
                scaleX: ciRect.width / max(ci.extent.width, 1),
                y: ciRect.height / max(ci.extent.height, 1)
            )).transformed(by: CGAffineTransform(translationX: ciRect.minX, y: ciRect.minY))
            output = scaled.composited(over: output).cropped(to: canvasRect)
        }

        // 1) 显示器屏幕：先按屏幕真实宽高比做无变形自适应排版（fill/fit + 构图），再透视贴合到显示器四边形。
        let screenAspect = DeskStudioGeometry.estimatedAspect(ofQuad: request.monitorQuad)
        let screenW = 1280
        let screenH = max(64, Int((CGFloat(screenW) / screenAspect).rounded()))
        let screenTexture = DeskStudioPrintComposer.monitorScreenTexture(
            artwork: request.artwork,
            composition: request.monitorComposition,
            width: screenW,
            height: screenH
        ) ?? request.artwork
        if let screen = perspectiveMapped(screenTexture, quad: request.monitorQuad, canvasHeight: canvasSize.height) {
            output = screen.composited(over: output).cropped(to: canvasRect)
        }

        // 2) 独立 3D 摆件图层（位于桌面后缘，可单独隐藏/显示）。
        if let fig = request.figurine {
            overlay(fig, in: request.figurineRect)
        }

        // 3) 桌垫：平面纹理（带圆角透明）透视贴合到桌垫四边形；加一层细微底边接触影增强落地感。
        if request.matQuad.count == 4,
           let mat = perspectiveMapped(request.matTexture, quad: request.matQuad, canvasHeight: canvasSize.height) {
            // 柔和桌垫接地投影：将桌垫 alpha 向下偏 3.5px 柔化变暗，放在桌垫本体下方。
            let shadowOffset = mat
                .transformed(by: CGAffineTransform(translationX: 0, y: -3.5))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.48),
                ])
                .applyingGaussianBlur(sigma: 3.2)
                .cropped(to: canvasRect)
            output = shadowOffset.composited(over: output).cropped(to: canvasRect)
            output = mat.composited(over: output).cropped(to: canvasRect)
        }

        // 4) 重绘键盘与鼠标及其阴影，恢复真实遮挡关系（隐藏对应物件时传 nil 即不绘制）。
        if let shadow = request.keyboardShadow { overlay(shadow, in: request.keyboardShadowRect) }
        if let shadow = request.mouseShadow { overlay(shadow, in: request.mouseShadowRect) }
        if let kb = request.keyboard { overlay(kb, in: request.keyboardRect) }
        if let ms = request.mouse { overlay(ms, in: request.mouseRect) }

        // 4) 氛围：夜间压暗环境并偏冷，暮色保持原样。
        if request.ambient == .night {
            output = applyNightAmbient(to: output, canvasRect: canvasRect)
        }

        return ciContext.createCGImage(output, from: canvasRect)
    }

    /// 将源图透视映射到 quad（quad 为左上原点坐标系，顺序：左上、右上、右下、左下）。
    static func perspectiveMapped(_ image: CGImage, quad: [CGPoint], canvasHeight: CGFloat) -> CIImage? {
        guard quad.count == 4 else { return nil }
        let input = CIImage(cgImage: image)
        // CI 坐标系 y 向上
        func p(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x, y: canvasHeight - q.y) }
        let tl = p(quad[0]), tr = p(quad[1]), br = p(quad[2]), bl = p(quad[3])
        guard let filter = CIFilter(name: "CIPerspectiveTransform") else { return nil }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(CIVector(x: tl.x, y: tl.y), forKey: "inputTopLeft")
        filter.setValue(CIVector(x: tr.x, y: tr.y), forKey: "inputTopRight")
        filter.setValue(CIVector(x: br.x, y: br.y), forKey: "inputBottomRight")
        filter.setValue(CIVector(x: bl.x, y: bl.y), forKey: "inputBottomLeft")
        guard var out = filter.outputImage else { return nil }
        // 部分系统上输出 extent 可能位于原点，统一平移对齐到 quad 包围盒。
        let bounds = CGRect(x: min(tl.x, tr.x, br.x, bl.x), y: min(tl.y, tr.y, br.y, bl.y), width: abs(tl.x - tr.x), height: abs(tl.y - bl.y))
        if abs(out.extent.minX - bounds.minX) > 1 || abs(out.extent.minY - bounds.minY) > 1 || abs(out.extent.width - bounds.width) > 1 || abs(out.extent.height - bounds.height) > 1 {
            let dx = bounds.minX - out.extent.minX
            let dy = bounds.minY - out.extent.minY
            // 仅当输出尺寸接近包围盒时平移，避免误挪动。
            if abs(out.extent.width - bounds.width) < 2 && abs(out.extent.height - bounds.height) < 2 {
                out = out.transformed(by: CGAffineTransform(translationX: dx, y: dy))
            }
        }
        return out
    }

    static func applyNightAmbient(to image: CIImage, canvasRect: CGRect) -> CIImage {
        var current = image
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(current, forKey: kCIInputImageKey)
            controls.setValue(-0.12, forKey: kCIInputBrightnessKey)
            controls.setValue(1.08, forKey: kCIInputSaturationKey)
            controls.setValue(1.06, forKey: kCIInputContrastKey)
            if let out = controls.outputImage { current = out }
        }
        if let temp = CIFilter(name: "CITemperatureAndTint") {
            temp.setValue(current, forKey: kCIInputImageKey)
            temp.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            temp.setValue(CIVector(x: 7600, y: 0), forKey: "inputTargetNeutral")
            if let out = temp.outputImage { current = out }
        }
        if let vignette = CIFilter(name: "CIVignette") {
            vignette.setValue(current, forKey: kCIInputImageKey)
            vignette.setValue(0.9, forKey: kCIInputIntensityKey)
            vignette.setValue(1.6, forKey: kCIInputRadiusKey)
            if let out = vignette.outputImage { current = out }
        }
        return current.cropped(to: canvasRect)
    }

    /// 输出 CGImage 平均亮度（用于回归测试与导出确认）。
    public static func averageLuminance(of image: CGImage) -> Double {
        let w = 32, h = 18
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            sum += (Double(pixels[i]) + Double(pixels[i + 1]) + Double(pixels[i + 2])) / 3.0
        }
        return sum / Double(w * h) / 255.0
    }
}
