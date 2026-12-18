import Foundation
import CoreML
import Vision
import CoreImage
import CoreGraphics
import ImageIO
import Accelerate
import simd

// MARK: - 路线 1 实拍桌面 AI 自动铺垫引擎（CoreML Depth Anything V2 + 逐物体 Vision 精抠 + 真实接触阴影融合）
//
// 纯 Apple 原生框架，零 Python 依赖：
// 1. 单图深度估计：DepthAnythingV2SmallF16（Apache-2.0，按需缓存于 App Support，不打进安装包）。
// 2. 视差空间 RANSAC：利用透视下 3D 平面在逆深度空间严格线性的性质，自动拟合真实书桌倾角与等深线，
//    按物理宽高比（900×400 等）自动生成无拉伸基准桌垫四边形。
// 3. 逐物体 Vision 精抠：用深度残差找出桌面上的独立前景连通域（真键盘、真鼠标、水杯、摆件等），
//    各自裁出带周边木桌边距的局部 ROI 喂给 macOS 原生 VNGenerateForegroundInstanceMaskRequest，
//    得到发丝级锐利轮廓，彻底消除深度图把键盘底部阴影误判成前景“棕色裙边”和鼠标吃边毛病。
// 4. 真实光影 + 接触 AO 阴影融合：提取原桌面局部光照/色温，并在精抠前景下方叠加物理接触暗影。
// 5. 缓存单图分析结果（AnalyzedPhotoScene）：换壁纸、调构图、切桌垫规格、切昼夜氛围时无需重跑 AI，~40ms 实时重绘。

public struct DeskStudioDepthGrid: Sendable {
    public let width: Int
    public let height: Int
    /// 归一化逆深度 [0, 1]（1 = 最近，0 = 最远）
    public let values: [Float]

    public init(width: Int, height: Int, values: [Float]) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.values = values
    }

    public func sample(u: Float, v: Float) -> Float {
        let fx = min(Float(width - 1), max(0, u * Float(width - 1)))
        let fy = min(Float(height - 1), max(0, v * Float(height - 1)))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(width - 1, x0 + 1), y1 = min(height - 1, y0 + 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        let top = values[y0 * width + x0] * (1 - tx) + values[y0 * width + x1] * tx
        let bot = values[y1 * width + x0] * (1 - tx) + values[y1 * width + x1] * tx
        return top * (1 - ty) + bot * ty
    }

    /// 生成保边平滑后的深度场，专门用于 2.5D 视差网格，避免键鼠边缘深度陡变产生橡皮泥拉丝变形。
    public func smoothedForParallax(passes: Int = 3) -> DeskStudioDepthGrid {
        guard width > 2, height > 2 else { return self }
        var cur = values
        var next = values
        for _ in 0..<max(1, passes) {
            for y in 1..<(height - 1) {
                let row = y * width
                for x in 1..<(width - 1) {
                    let i = row + x
                    let sum = cur[i] * 4
                        + cur[i - 1] * 2 + cur[i + 1] * 2
                        + cur[i - width] * 2 + cur[i + width] * 2
                        + cur[i - width - 1] + cur[i - width + 1]
                        + cur[i + width - 1] + cur[i + width + 1]
                    next[i] = sum / 16.0
                }
            }
            cur = next
        }
        return DeskStudioDepthGrid(width: width, height: height, values: cur)
    }
}

public struct DeskStudioPlaneModel: Sendable {
    public var a: Float
    public var b: Float
    public var c: Float
    public var inlierRatio: Float
    public var residualStd: Float

    public func evaluate(u: Float, v: Float) -> Float {
        a * u + b * v + c
    }
}

/// 单张实拍桌面照片的一次性分析缓存（分析一次，后续换画/调构图/切规格毫秒级重绘）。
public struct DeskStudioAnalyzedPhoto: @unchecked Sendable {
    public let photoWidth: Int
    public let photoHeight: Int
    public let photoCG: CGImage
    public let photoBytes: [UInt8]
    public let blurBytes: [UInt8]
    public let depthGrid: DeskStudioDepthGrid
    public let parallaxDepthGrid: DeskStudioDepthGrid
    public let plane: DeskStudioPlaneModel
    public let fgResidualGrid: [Float]
    /// 逐物体 Vision 精抠后的全分辨率前景遮挡蒙版 [0, 1]（1 = 真键盘/真鼠标等实体，0 = 桌面）
    public let fgMask: [Float]
    /// 紧贴前景底部的接触 AO 阴影图 [0, 1]
    public let tightShadow: [Float]
    /// 柔和外扩落地阴影图 [0, 1]
    public let softShadow: [Float]
    /// 裸桌面中位亮度（用于还原房间真实明暗分布）
    public let deskMedianLum: Float
    /// 自动 3D 拟合出的 900×400 基准桌垫四边形（归一化 0…1，TL/TR/BR/BL）
    public let autoMatBaseQuadNormalized: [CGPoint]
    /// 自动检出的显示器屏幕四边形（归一化 0…1，nil 表示未检出显著显示器）
    public let autoMonitorQuadNormalized: [CGPoint]?
    /// 自动检出并精抠的前景物体数量
    public let detectedForegroundCount: Int
    /// 是否使用了 CoreML 深度模型（false 表示无模型时的降级纯 Vision 分析）
    public let usedDepthModel: Bool
}

public enum DeskStudioPhotoTryOnEngine {
    public static let modelBundleName = "DepthAnythingV2SmallF16"

    private static let ciContext: CIContext = {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: cs,
            .outputColorSpace: cs,
            .cacheIntermediates: false,
        ])
    }()

    // MARK: - 模型定位与按需缓存

    public static var cachedCompiledModelURL: URL {
        DeskStudioStore.shared.rootURL
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("\(modelBundleName).mlmodelc", isDirectory: true)
    }

    /// 查找本地已就绪的 CoreML 编译模型（App Support 缓存 > 环境变量 > 开发期本地目录 > Bundle）。
    public static func locateCompiledDepthModel() -> URL? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["WAIFUX_DESK_DEPTH_MODEL_PATH"], !env.isEmpty {
            let u = URL(fileURLWithPath: env)
            if fm.fileExists(atPath: u.path) { return u }
        }
        let appSupport = cachedCompiledModelURL
        if fm.fileExists(atPath: appSupport.path) { return appSupport }

        if let bundled = Bundle.main.url(forResource: modelBundleName, withExtension: "mlmodelc") {
            return bundled
        }

        // 开发态回溯仓库内已预编译模型（避免开发期重复下载 48MB）
        var roots: [URL] = [URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true), Bundle.main.bundleURL]
        if let exec = Bundle.main.executableURL { roots.append(exec.deletingLastPathComponent()) }
        for root in roots {
            var cur = root
            for _ in 0..<8 {
                let candidate = cur
                    .appendingPathComponent("tmp/desk-studio-route1/models/compiled/\(modelBundleName).mlmodelc", isDirectory: true)
                if fm.fileExists(atPath: candidate.path) { return candidate }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }
        return nil
    }

    /// 为内置写真桌面（1672×941）生成无畸变、平滑连续的 2.5D 深度场（零模型依赖、零拉丝、开箱即用）。
    public static func makeBuiltinDepthGrid(width: Int = 160, height: Int = 90) -> DeskStudioDepthGrid {
        var vals = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let v = Float(y) / Float(max(1, height - 1))
            for x in 0..<width {
                let u = Float(x) / Float(max(1, width - 1))
                let d: Float
                if v < 0.56 {
                    // 后墙（最远）+ 中央显示器屏幕平面略靠前 + 左侧暖灯/小狐狸微微靠前
                    var base: Float = 0.14 + 0.08 * (v / 0.56)
                    if u >= 0.28 && u <= 0.72 && v >= 0.10 && v <= 0.52 {
                        // 显示器屏幕略突出于后墙，产生细腻立体视差
                        let edgeU = min((u - 0.28) / 0.04, (0.72 - u) / 0.04)
                        let edgeV = min((v - 0.10) / 0.04, (0.52 - v) / 0.04)
                        let blend = min(1, max(0, min(edgeU, edgeV)))
                        base += 0.14 * blend
                    } else if u >= 0.14 && u <= 0.26 && v >= 0.43 && v <= 0.58 {
                        // 左侧 3D 摆件微凸
                        let du = (u - 0.20) / 0.06
                        let dv = (v - 0.51) / 0.08
                        let r2 = du * du + dv * dv
                        if r2 < 1 { base += 0.10 * (1 - r2) }
                    }
                    d = base
                } else {
                    // 胡桃木桌面从后缘 (v=0.56) 平滑倾斜至前缘 (v=1.0)
                    let t = (v - 0.56) / 0.44
                    var deskD = 0.24 + 0.74 * t
                    // 键盘与鼠标区域的极柔和微隆起（幅度克制，避免斜看拉丝，保留立体层次）
                    if u >= 0.35 && u <= 0.65 && v >= 0.67 && v <= 0.83 {
                        let du = (u - 0.50) / 0.15
                        let dv = (v - 0.75) / 0.08
                        let w = max(0, 1 - du * du) * max(0, 1 - dv * dv)
                        deskD += 0.045 * w
                    } else if u >= 0.67 && u <= 0.78 && v >= 0.71 && v <= 0.81 {
                        let du = (u - 0.725) / 0.055
                        let dv = (v - 0.76) / 0.05
                        let w = max(0, 1 - du * du - dv * dv)
                        deskD += 0.028 * w
                    }
                    d = min(1.0, deskD)
                }
                vals[y * width + x] = d
            }
        }
        return DeskStudioDepthGrid(width: width, height: height, values: vals).smoothedForParallax(passes: 4)
    }

    // MARK: - 实拍照片一次性分析（Depth + RANSAC + 逐物体 Vision 精抠）

    public static func analyzeRealPhoto(_ photo: CGImage, modelURL: URL? = locateCompiledDepthModel()) -> DeskStudioAnalyzedPhoto? {
        let W = photo.width
        let H = photo.height
        guard W >= 64, H >= 64,
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let photoBytes = rgbaBytes(of: photo, width: W, height: H, colorSpace: cs) else {
            return nil
        }

        // 1) 深度估计（优先 CoreML Depth Anything V2，缺失时平滑退化为内置桌面深度先验）
        let depthGrid: DeskStudioDepthGrid
        let usedDepthModel: Bool
        if let modelURL, let inferred = inferDepth(modelURL: modelURL, image: photo) {
            depthGrid = inferred
            usedDepthModel = true
        } else {
            depthGrid = makeBuiltinDepthGrid(width: 240, height: 180)
            usedDepthModel = false
        }

        // 2) 视差空间 RANSAC 拟合 3D 桌面平面
        let plane = fitDeskPlaneRANSAC(depthGrid: depthGrid)
        let (deskMaskGrid, fgResidualGrid) = classifyDeskAndForeground(depthGrid: depthGrid, plane: plane)

        // 3) 计算 900×400 基准桌垫的真实 3D 透视四角（严格保持 2.25 物理宽高比）
        let autoMatPx = computePhysicalMatQuad(
            depthGrid: depthGrid,
            deskMask: deskMaskGrid,
            plane: plane,
            photoWidth: W,
            photoHeight: H,
            matAspect: Float(DeskStudioMatSpec.defaultMM.aspect)
        )
        let autoMatNorm = autoMatPx.map {
            CGPoint(x: min(1, max(0, $0.x / CGFloat(W))), y: min(1, max(0, $0.y / CGFloat(H))))
        }

        // 4) 整图轻量 Vision 尝试检测显著显示器区域（上半幅矩形主体，供实拍自动同步壁纸或校准初值）
        let autoMonitorNorm = detectMonitorQuad(in: photo, width: W, height: H)

        // 5) 深度连通域发现 + 逐物体 Vision VNGenerateForegroundInstanceMaskRequest 发丝级精抠！
        //    扫描整个桌面操作区域（不只局限于初始 900×400），这样用户之后拖大/换规格时遮挡依然完整。
        let fgSeedThresh: Float = max(0.017, plane.residualStd * 2.25)
        let components = findForegroundBoxes(
            depthGrid: depthGrid,
            fgResidualGrid: fgResidualGrid,
            threshold: fgSeedThresh,
            photoWidth: W,
            photoHeight: H
        )

        var finalFG = [Float](repeating: 0, count: W * H)
        var visionCovered = [Bool](repeating: false, count: W * H)
        var detectedCount = 0

        for box in components {
            // 向外扩 35%~45% 留出干净的周边桌面，让 Vision 把中间的键盘/鼠标/水杯当唯一前景实体抠出
            let padX = max(36, box.width * 0.35)
            let padY = max(36, box.height * 0.45)
            let rx0 = max(0, Int(floor(box.minX - padX)))
            let ry0 = max(0, Int(floor(box.minY - padY)))
            let rx1 = min(W, Int(ceil(box.maxX + padX)))
            let ry1 = min(H, Int(ceil(box.maxY + padY)))
            let rw = rx1 - rx0
            let rh = ry1 - ry0
            guard rw >= 24, rh >= 24,
                  let crop = photo.cropping(to: CGRect(x: rx0, y: ry0, width: rw, height: rh)) else { continue }

            let req = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: crop, options: [:])
            guard (try? handler.perform([req])) != nil,
                  let obs = req.results?.first, !obs.allInstances.isEmpty,
                  let pb = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
            else { continue }

            let ciMask = CIImage(cvPixelBuffer: pb)
            guard let cgMask = ciContext.createCGImage(ciMask, from: ciMask.extent),
                  let mBytes = rgbaBytes(of: cgMask, width: rw, height: rh, colorSpace: cs)
            else { continue }

            // 验证 Vision 抠出的物体与深度前景高度重合，避免误抠无关背景
            var hits = 0
            var total = 0
            for ly in stride(from: 0, to: rh, by: 2) {
                for lx in stride(from: 0, to: rw, by: 2) {
                    let mv = Float(mBytes[(ly * rw + lx) * 4]) / 255.0
                    if mv > 0.35 {
                        total += 1
                        let gx = rx0 + lx
                        let gy = ry0 + ly
                        let r = sampleGrid(fgResidualGrid, width: depthGrid.width, height: depthGrid.height, u: Float(gx) / Float(W - 1), v: Float(gy) / Float(H - 1))
                        if r > fgSeedThresh * 0.32 { hits += 1 }
                    }
                }
            }
            let overlap = Float(hits) / Float(max(1, total))
            if overlap > 0.25 && total > 20 {
                detectedCount += 1
                for ly in 0..<rh {
                    let gy = ry0 + ly
                    for lx in 0..<rw {
                        let gx = rx0 + lx
                        let mv = Float(mBytes[(ly * rw + lx) * 4]) / 255.0
                        let sharp = min(1, max(0, (mv - 0.12) / 0.76))
                        let smooth = sharp * sharp * (3 - 2 * sharp)
                        let gIdx = gy * W + gx
                        if smooth > finalFG[gIdx] { finalFG[gIdx] = smooth }
                        if gx >= Int(box.minX - 10) && gx <= Int(box.maxX + 10)
                            && gy >= Int(box.minY - 10) && gy <= Int(box.maxY + 26) {
                            visionCovered[gIdx] = true
                        }
                    }
                }
            }
        }

        // 未被 Vision 覆盖的强深度突起物体（兜底回退，高阈值避免误把底部投影判成前景）
        if usedDepthModel {
            let fbLow: Float = max(0.028, plane.residualStd * 3.4)
            let fbHigh: Float = max(0.045, plane.residualStd * 5.0)
            for y in Int(Float(H) * 0.45)..<H {
                let v = Float(y) / Float(H - 1)
                for x in 0..<W {
                    let idx = y * W + x
                    if visionCovered[idx] { continue }
                    let res = sampleGrid(fgResidualGrid, width: depthGrid.width, height: depthGrid.height, u: Float(x) / Float(W - 1), v: v)
                    if res > fbLow {
                        let t = min(1, max(0, (res - fbLow) / max(1e-4, fbHigh - fbLow)))
                        finalFG[idx] = max(finalFG[idx], t * t * (3 - 2 * t))
                    }
                }
            }
        }

        // 6) 基于精抠前景生成紧致接触 AO 阴影图 + 柔和落地投影图
        var fgMaskU8 = [UInt8](repeating: 0, count: W * H * 4)
        for i in 0..<(W * H) {
            let v = UInt8(min(255, max(0, Int((finalFG[i] * 255).rounded()))))
            fgMaskU8[i * 4] = v
            fgMaskU8[i * 4 + 1] = v
            fgMaskU8[i * 4 + 2] = v
            fgMaskU8[i * 4 + 3] = 255
        }
        var tightShadow = [Float](repeating: 0, count: W * H)
        var softShadow = [Float](repeating: 0, count: W * H)
        if let fgCG = makeCGImage(bytes: fgMaskU8, width: W, height: H, colorSpace: cs) {
            let ciFG = CIImage(cgImage: fgCG).clampedToExtent()
            let fullRect = CGRect(x: 0, y: 0, width: W, height: H)
            let tightCI = ciFG
                .transformed(by: CGAffineTransform(translationX: 1.5, y: -4.0))
                .applyingGaussianBlur(sigma: 4.5)
                .cropped(to: fullRect)
            let softCI = ciFG
                .transformed(by: CGAffineTransform(translationX: 4.0, y: -9.5))
                .applyingGaussianBlur(sigma: 13.0)
                .cropped(to: fullRect)
            if let tCG = ciContext.createCGImage(tightCI, from: fullRect),
               let tBytes = rgbaBytes(of: tCG, width: W, height: H, colorSpace: cs) {
                for i in 0..<(W * H) { tightShadow[i] = Float(tBytes[i * 4]) / 255.0 }
            }
            if let sCG = ciContext.createCGImage(softCI, from: fullRect),
               let sBytes = rgbaBytes(of: sCG, width: W, height: H, colorSpace: cs) {
                for i in 0..<(W * H) { softShadow[i] = Float(sBytes[i * 4]) / 255.0 }
            }
        }

        // 7) 统计裸桌面亮度基准 + 预计算柔和桌面光照模糊图（过滤细木纹、保留台灯光斑与自然暗角）
        var bareLums: [Float] = []
        bareLums.reserveCapacity(12000)
        for y in stride(from: 0, to: H, by: 4) {
            let v = Float(y) / Float(H - 1)
            for x in stride(from: 0, to: W, by: 4) {
                let u = Float(x) / Float(W - 1)
                let res = sampleGrid(fgResidualGrid, width: depthGrid.width, height: depthGrid.height, u: u, v: v)
                let isDesk = sampleGrid(deskMaskGrid, width: depthGrid.width, height: depthGrid.height, u: u, v: v)
                if isDesk > 0.6 && abs(res) < max(0.015, plane.residualStd * 1.6) && finalFG[y * W + x] < 0.05 {
                    let p = (y * W + x) * 4
                    bareLums.append((0.299 * Float(photoBytes[p]) + 0.587 * Float(photoBytes[p + 1]) + 0.114 * Float(photoBytes[p + 2])) / 255.0)
                }
            }
        }
        bareLums.sort()
        let deskMedianLum: Float = bareLums.isEmpty ? 0.35 : max(0.08, bareLums[Int(Float(bareLums.count) * 0.58)])

        let fullRect = CGRect(x: 0, y: 0, width: W, height: H)
        let blurCI = CIImage(cgImage: photo)
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 5.0])
            .cropped(to: fullRect)
        let blurBytes = ciContext.createCGImage(blurCI, from: fullRect)
            .flatMap { rgbaBytes(of: $0, width: W, height: H, colorSpace: cs) } ?? photoBytes

        // 8) 为 2.5D 视差预生成柔和去阶梯的深度场（防止键盘/鼠标边缘在斜看时拉丝变形）
        let parallaxDepth = depthGrid.smoothedForParallax(passes: 5)

        return DeskStudioAnalyzedPhoto(
            photoWidth: W,
            photoHeight: H,
            photoCG: photo,
            photoBytes: photoBytes,
            blurBytes: blurBytes,
            depthGrid: depthGrid,
            parallaxDepthGrid: parallaxDepth,
            plane: plane,
            fgResidualGrid: fgResidualGrid,
            fgMask: finalFG,
            tightShadow: tightShadow,
            softShadow: softShadow,
            deskMedianLum: deskMedianLum,
            autoMatBaseQuadNormalized: autoMatNorm,
            autoMonitorQuadNormalized: autoMonitorNorm,
            detectedForegroundCount: detectedCount,
            usedDepthModel: usedDepthModel
        )
    }

    // MARK: - 实拍照片毫秒级实时重合成（换画/调构图/切规格/切氛围）

    public static func renderTryOn(
        analyzed: DeskStudioAnalyzedPhoto,
        artwork: CGImage,
        matSpec: DeskStudioMatSpec,
        matComposition: DeskStudioComposition,
        monitorComposition: DeskStudioComposition,
        hideMat: Bool,
        ambient: DeskStudioAmbient,
        customMatBaseQuadNormalized: [CGPoint]? = nil,
        customMonitorQuadNormalized: [CGPoint]? = nil
    ) -> CGImage? {
        let W = analyzed.photoWidth
        let H = analyzed.photoHeight
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let fullRect = CGRect(x: 0, y: 0, width: W, height: H)

        var outBytes = analyzed.photoBytes

        // 1) 若用户通过「校准」显式指定了实拍照片里的显示器四角，则把自适应显示器画面透视贴合进去；
        //    默认未校准时保留用户原照片里的真实显示器画面，避免多屏/斜拍/暗底壁纸出现半截接缝。
        if let monNorm = customMonitorQuadNormalized, monNorm.count == 4 {
            let monQuad = monNorm.map { CGPoint(x: $0.x * CGFloat(W), y: $0.y * CGFloat(H)) }
            let monAspect = DeskStudioGeometry.estimatedAspect(ofQuad: monQuad)
            let monW = 1280
            let monH = max(64, Int((CGFloat(monW) / monAspect).rounded()))
            if let monTex = DeskStudioPrintComposer.monitorScreenTexture(artwork: artwork, composition: monitorComposition, width: monW, height: monH),
               let warpedMon = perspectiveWarp(monTex, quad: monQuad, width: W, height: H, colorSpace: cs) {
                for i in 0..<(W * H) {
                    let p = i * 4
                    let a = Float(warpedMon[p + 3]) / 255.0
                    if a <= 0.002 { continue }
                    // 保留轻微显示器高光融合
                    let fg = analyzed.fgMask[i]
                    let vis = a * (1.0 - fg)
                    if vis <= 0.002 { continue }
                    let sr = Float(warpedMon[p]) / max(0.01, a)
                    let sg = Float(warpedMon[p + 1]) / max(0.01, a)
                    let sb = Float(warpedMon[p + 2]) / max(0.01, a)
                    outBytes[p] = UInt8(min(255, max(0, Int((sr * vis + Float(outBytes[p]) * (1 - vis)).rounded()))))
                    outBytes[p + 1] = UInt8(min(255, max(0, Int((sg * vis + Float(outBytes[p + 1]) * (1 - vis)).rounded()))))
                    outBytes[p + 2] = UInt8(min(255, max(0, Int((sb * vis + Float(outBytes[p + 2]) * (1 - vis)).rounded()))))
                }
            }
        }

        // 2) 铺设透视桌垫 + 逐物体 Vision 前景遮挡 + 真实桌面光影与接触 AO 阴影融合
        if !hideMat {
            let baseNorm = customMatBaseQuadNormalized ?? analyzed.autoMatBaseQuadNormalized
            let basePx = baseNorm.map { CGPoint(x: $0.x * CGFloat(W), y: $0.y * CGFloat(H)) }
            let targetQuad = DeskStudioGeometry.scaledMatQuad(base: basePx, spec: matSpec)

            let texW = 1400
            let texH = max(256, Int((CGFloat(texW) / matSpec.aspect).rounded()))
            if let matFlat = DeskStudioPrintComposer.flatMatForScene(artwork: artwork, composition: matComposition, width: texW, height: min(texH, 1600)),
               let matBytes = perspectiveWarp(matFlat, quad: targetQuad, width: W, height: H, colorSpace: cs) {

                let bgLow: Float = -max(0.034, analyzed.plane.residualStd * 4.0)
                let bgHigh: Float = -max(0.017, analyzed.plane.residualStd * 2.1)
                let photoBytes = analyzed.photoBytes
                let blurBytes = analyzed.blurBytes
                let deskMedian = analyzed.deskMedianLum
                let useDepthBG = analyzed.usedDepthModel

                for y in 0..<H {
                    let v = Float(y) / Float(max(1, H - 1))
                    for x in 0..<W {
                        let idx = y * W + x
                        let p = idx * 4
                        let matA = Float(matBytes[p + 3]) / 255.0
                        if matA <= 0.002 { continue }

                        let fg = analyzed.fgMask[idx]
                        var bg: Float = 0
                        if useDepthBG {
                            let res = sampleGrid(analyzed.fgResidualGrid, width: analyzed.depthGrid.width, height: analyzed.depthGrid.height, u: Float(x) / Float(max(1, W - 1)), v: v)
                            let tb = min(1, max(0, (bgHigh - res) / max(1e-4, bgHigh - bgLow)))
                            bg = tb * tb * (3 - 2 * tb)
                        }
                        let vis = matA * (1.0 - fg) * (1.0 - bg)
                        if vis <= 0.002 { continue }

                        let blurLum = (0.299 * Float(blurBytes[p]) + 0.587 * Float(blurBytes[p + 1]) + 0.114 * Float(blurBytes[p + 2])) / 255.0
                        let rawLum = (0.299 * Float(photoBytes[p]) + 0.587 * Float(photoBytes[p + 1]) + 0.114 * Float(photoBytes[p + 2])) / 255.0
                        let effectiveLum = min(blurLum, rawLum * 0.58 + blurLum * 0.42)
                        let rawRatio = effectiveLum / deskMedian
                        var shade = min(1.22, max(0.36, 0.28 + 0.72 * rawRatio))

                        // 紧贴键盘/鼠标底部的真实接触阴影 + 柔和外扩影
                        let contactAO = (1.0 - analyzed.tightShadow[idx] * 0.42) * (1.0 - analyzed.softShadow[idx] * 0.24)
                        shade = max(0.24, shade * contactAO)

                        // 柔和渗透 20% 原桌面暖/冷环境色温
                        let envR = min(1.18, max(0.84, (Float(blurBytes[p]) / 255.0) / max(0.05, blurLum)))
                        let envG = min(1.12, max(0.88, (Float(blurBytes[p + 1]) / 255.0) / max(0.05, blurLum)))
                        let envB = min(1.18, max(0.84, (Float(blurBytes[p + 2]) / 255.0) / max(0.05, blurLum)))
                        let tintR = 1.0 + (envR - 1.0) * 0.20
                        let tintG = 1.0 + (envG - 1.0) * 0.20
                        let tintB = 1.0 + (envB - 1.0) * 0.20

                        let mr = min(255, (Float(matBytes[p]) / max(0.01, matA)) * shade * tintR)
                        let mg = min(255, (Float(matBytes[p + 1]) / max(0.01, matA)) * shade * tintG)
                        let mb = min(255, (Float(matBytes[p + 2]) / max(0.01, matA)) * shade * tintB)

                        outBytes[p] = UInt8(min(255, max(0, Int((mr * vis + Float(outBytes[p]) * (1 - vis)).rounded()))))
                        outBytes[p + 1] = UInt8(min(255, max(0, Int((mg * vis + Float(outBytes[p + 1]) * (1 - vis)).rounded()))))
                        outBytes[p + 2] = UInt8(min(255, max(0, Int((mb * vis + Float(outBytes[p + 2]) * (1 - vis)).rounded()))))
                        outBytes[p + 3] = 255
                    }
                }
            }
        }

        guard let baseCG = makeCGImage(bytes: outBytes, width: W, height: H, colorSpace: cs) else { return nil }
        if ambient == .night {
            let nightCI = DeskStudioCompositor.applyNightAmbient(to: CIImage(cgImage: baseCG), canvasRect: fullRect)
            return ciContext.createCGImage(nightCI, from: fullRect) ?? baseCG
        }
        return baseCG
    }

    // MARK: - 内部算法实现

    private static func inferDepth(modelURL: URL, image: CGImage) -> DeskStudioDepthGrid? {
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .all
            let mlModel = try MLModel(contentsOf: modelURL, configuration: cfg)
            let vnModel = try VNCoreMLModel(for: mlModel)

            var pbOut: CVPixelBuffer?
            var arrOut: MLMultiArray?
            let req = VNCoreMLRequest(model: vnModel) { r, _ in
                if let o = r.results?.first as? VNPixelBufferObservation {
                    pbOut = o.pixelBuffer
                } else if let o = r.results?.first as? VNCoreMLFeatureValueObservation {
                    pbOut = o.featureValue.imageBufferValue
                    arrOut = o.featureValue.multiArrayValue
                }
            }
            req.imageCropAndScaleOption = .scaleFill
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])

            if let pb = pbOut { return extractDepthGrid(from: pb) }
            if let arr = arrOut { return extractDepthGrid(from: arr) }
            return nil
        } catch {
            return nil
        }
    }

    // Intel macOS 不提供 Swift.Float16；交给 vImage 按源行距解码 FP16，输出紧排的 Float。
    private static func convertHalfDepth(
        _ base: UnsafeRawPointer, rowBytes: Int, width: Int, height: Int, into raw: inout [Float]
    ) -> Bool {
        var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base),
                                height: vImagePixelCount(height), width: vImagePixelCount(width),
                                rowBytes: rowBytes)
        return raw.withUnsafeMutableBytes { bytes in
            var dst = vImage_Buffer(data: bytes.baseAddress, height: src.height, width: src.width,
                                    rowBytes: width * MemoryLayout<Float>.stride)
            return vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
    }

    private static func extractDepthGrid(from pb: CVPixelBuffer) -> DeskStudioDepthGrid? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }

        var raw = [Float](repeating: 0, count: w * h)
        if fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_OneComponent32Float {
            for y in 0..<h {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
                for x in 0..<w { raw[y * w + x] = row[x] }
            }
        } else if fmt == kCVPixelFormatType_DepthFloat16 || fmt == kCVPixelFormatType_OneComponent16Half {
            guard convertHalfDepth(base, rowBytes: bpr, width: w, height: h, into: &raw) else { return nil }
        } else if fmt == kCVPixelFormatType_OneComponent8 {
            for y in 0..<h {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { raw[y * w + x] = Float(row[x]) / 255.0 }
            }
        } else {
            return nil
        }
        return normalizeDepth(raw, width: w, height: h)
    }

    private static func extractDepthGrid(from arr: MLMultiArray) -> DeskStudioDepthGrid? {
        let shape = arr.shape.map { $0.intValue }
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2]
        let w = shape[shape.count - 1]
        guard w > 0, h > 0 else { return nil }
        let count = w * h
        var raw = [Float](repeating: 0, count: count)
        switch arr.dataType {
        case .float32:
            let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { raw[i] = p[i] }
        // vImage 要求行内连续；其他布局交给下方 Core ML 下标读取。
        case .float16 where arr.strides.last?.intValue == 1:
            let rowBytes = arr.strides[shape.count - 2].intValue * MemoryLayout<UInt16>.stride
            let converted = arr.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                return convertHalfDepth(base, rowBytes: rowBytes, width: w, height: h, into: &raw)
            }
            guard converted else { return nil }
        case .double:
            let p = arr.dataPointer.assumingMemoryBound(to: Double.self)
            for i in 0..<count { raw[i] = Float(p[i]) }
        default:
            for i in 0..<count { raw[i] = arr[i].floatValue }
        }
        return normalizeDepth(raw, width: w, height: h)
    }

    private static func normalizeDepth(_ raw: [Float], width: Int, height: Int) -> DeskStudioDepthGrid {
        var minV = Float.greatestFiniteMagnitude
        var maxV = -Float.greatestFiniteMagnitude
        for v in raw where v.isFinite {
            if v < minV { minV = v }
            if v > maxV { maxV = v }
        }
        let span = max(1e-5, maxV - minV)
        var norm = raw.map { ($0 - minV) / span }

        var topSum = 0.0, botSum = 0.0
        for y in 0..<max(1, height / 5) {
            for x in 0..<width { topSum += Double(norm[y * width + x]) }
        }
        for y in (height * 4 / 5)..<height {
            for x in 0..<width { botSum += Double(norm[y * width + x]) }
        }
        if botSum < topSum {
            norm = norm.map { 1.0 - $0 }
        }
        return DeskStudioDepthGrid(width: width, height: height, values: norm)
    }

    private static func fitDeskPlaneRANSAC(depthGrid: DeskStudioDepthGrid) -> DeskStudioPlaneModel {
        let w = depthGrid.width
        let h = depthGrid.height
        var samples: [(u: Float, v: Float, d: Float)] = []
        let stepX = max(1, w / 90)
        let stepY = max(1, h / 90)
        for y in stride(from: Int(Float(h) * 0.52), to: Int(Float(h) * 0.96), by: stepY) {
            let v = Float(y) / Float(max(1, h - 1))
            for x in stride(from: Int(Float(w) * 0.05), to: Int(Float(w) * 0.95), by: stepX) {
                let u = Float(x) / Float(max(1, w - 1))
                samples.append((u, v, depthGrid.values[y * w + x]))
            }
        }
        guard samples.count >= 12 else {
            return DeskStudioPlaneModel(a: 0, b: 1.5, c: -0.5, inlierRatio: 0.5, residualStd: 0.01)
        }

        var rng: UInt64 = 0x517cc1b727220a95
        func nextIdx(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(bound))
        }

        let inlierTol: Float = 0.018
        var bestA: Float = 0, bestB: Float = 1.5, bestC: Float = -0.5
        var bestScore: Float = -1

        for _ in 0..<1600 {
            let p0 = samples[nextIdx(samples.count)]
            let p1 = samples[nextIdx(samples.count)]
            let p2 = samples[nextIdx(samples.count)]
            let mat = simd_float3x3(
                SIMD3<Float>(p0.u, p1.u, p2.u),
                SIMD3<Float>(p0.v, p1.v, p2.v),
                SIMD3<Float>(1, 1, 1)
            )
            if abs(simd_determinant(mat)) < 1e-4 { continue }
            let abc = simd_inverse(mat) * SIMD3<Float>(p0.d, p1.d, p2.d)
            if abc.y < 0.15 || abc.y > 4.0 || abs(abc.x) > 1.2 { continue }

            var score: Float = 0
            for s in samples {
                let r = s.d - (abc.x * s.u + abc.y * s.v + abc.z)
                if abs(r) < inlierTol {
                    score += 1.0 - abs(r) / inlierTol * 0.35
                } else if r < -inlierTol * 2.0 {
                    score -= 0.15
                }
            }
            if score > bestScore {
                bestScore = score
                bestA = abc.x; bestB = abc.y; bestC = abc.z
            }
        }

        var ata = simd_double3x3(0)
        var atb = SIMD3<Double>(0, 0, 0)
        var inlierCount = 0
        for s in samples {
            let r = s.d - (bestA * s.u + bestB * s.v + bestC)
            if abs(r) < inlierTol * 1.15 {
                let x = SIMD3<Double>(Double(s.u), Double(s.v), 1.0)
                ata += simd_double3x3(x * x.x, x * x.y, x * x.z)
                atb += x * Double(s.d)
                inlierCount += 1
            }
        }
        if inlierCount >= 20, abs(simd_determinant(ata)) > 1e-10 {
            let refined = simd_inverse(ata) * atb
            bestA = Float(refined.x); bestB = Float(refined.y); bestC = Float(refined.z)
        }
        var sqErr = 0.0
        for s in samples {
            let r = s.d - (bestA * s.u + bestB * s.v + bestC)
            if abs(r) < inlierTol * 1.15 { sqErr += Double(r * r) }
        }
        let std = Float(sqrt(sqErr / Double(max(1, inlierCount))))
        return DeskStudioPlaneModel(
            a: bestA, b: bestB, c: bestC,
            inlierRatio: Float(inlierCount) / Float(max(1, samples.count)),
            residualStd: max(0.004, std)
        )
    }

    private static func classifyDeskAndForeground(depthGrid: DeskStudioDepthGrid, plane: DeskStudioPlaneModel) -> ([Float], [Float]) {
        let w = depthGrid.width, h = depthGrid.height
        var deskMask = [Float](repeating: 0, count: w * h)
        var fgRes = [Float](repeating: 0, count: w * h)
        let deskTol = max(0.024, plane.residualStd * 2.8)
        for y in 0..<h {
            let v = Float(y) / Float(max(1, h - 1))
            for x in 0..<w {
                let u = Float(x) / Float(max(1, w - 1))
                let res = depthGrid.values[y * w + x] - plane.evaluate(u: u, v: v)
                fgRes[y * w + x] = res
                if v >= 0.42 && abs(res) <= deskTol { deskMask[y * w + x] = 1.0 }
            }
        }
        return (deskMask, fgRes)
    }

    private static func computePhysicalMatQuad(
        depthGrid: DeskStudioDepthGrid,
        deskMask: [Float],
        plane: DeskStudioPlaneModel,
        photoWidth: Int,
        photoHeight: Int,
        matAspect: Float
    ) -> [CGPoint] {
        let w = depthGrid.width, h = depthGrid.height
        var vHits: [Float] = [], uHits: [Float] = []
        for y in Int(Float(h) * 0.45)..<Int(Float(h) * 0.97) {
            var rowCount = 0
            for x in 0..<w where deskMask[y * w + x] > 0.5 {
                rowCount += 1
                uHits.append(Float(x) / Float(max(1, w - 1)))
            }
            if Float(rowCount) / Float(w) > 0.16 {
                vHits.append(Float(y) / Float(max(1, h - 1)))
            }
        }
        let vTop = vHits.min() ?? 0.60
        let vBot = vHits.max() ?? 0.92
        uHits.sort()
        let uMin = uHits.isEmpty ? 0.08 : uHits[Int(Float(uHits.count) * 0.05)]
        let uMax = uHits.isEmpty ? 0.92 : uHits[Int(Float(uHits.count) * 0.95)]

        let aspectImg = Float(photoWidth) / Float(max(1, photoHeight))
        let focalX: Float = 0.92
        let focalY: Float = focalX * aspectImg
        let uCenter = (uMin + uMax) * 0.5
        let vCenter = vTop + (vBot - vTop) * 0.58
        let dTop = plane.evaluate(u: uCenter, v: vTop)
        let dBot = plane.evaluate(u: uCenter, v: vBot)
        let shift = max(0.05, dBot - dTop) / 0.72 - dTop

        func unproject(u: Float, v: Float) -> SIMD3<Float> {
            let z = 1.0 / max(0.05, plane.evaluate(u: u, v: v) + shift)
            return SIMD3<Float>((u - 0.5) / focalX * z, (v - 0.5) / focalY * z, z)
        }
        func project(_ p: SIMD3<Float>) -> CGPoint {
            let u = (p.x / max(0.05, p.z)) * focalX + 0.5
            let v = (p.y / max(0.05, p.z)) * focalY + 0.5
            return CGPoint(x: CGFloat(u) * CGFloat(photoWidth), y: CGFloat(v) * CGFloat(photoHeight))
        }

        let isoLen = max(1e-4, hypotf(plane.b, plane.a))
        let pCenter = unproject(u: uCenter, v: vCenter)
        let pRight = unproject(u: min(0.95, uCenter + plane.b / isoLen * 0.22), v: min(0.96, max(0.42, vCenter - plane.a / isoLen * 0.22)))
        let pFront = unproject(u: uCenter, v: min(0.95, vTop + (vBot - vTop) * 0.88))
        let pBack = unproject(u: uCenter, v: vTop + (vBot - vTop) * 0.16)

        let rightDir = simd_normalize(pRight - pCenter)
        let normal = simd_normalize(simd_cross(rightDir, pFront - pBack))
        let fwdDir = simd_normalize(simd_cross(normal, rightDir))

        let deskDepth = simd_dot(pFront - pBack, fwdDir)
        let deskWidth = simd_dot(unproject(u: uMax, v: vCenter) - unproject(u: uMin, v: vCenter), rightDir)

        var matD = max(0.05, deskDepth * 0.72)
        var matW = matD * matAspect
        if matW > deskWidth * 0.76 {
            matW = deskWidth * 0.76
            matD = matW / matAspect
        }

        let hw = matW * 0.5
        let hd = matD * 0.5
        return [
            project(pCenter - rightDir * hw - fwdDir * hd),
            project(pCenter + rightDir * hw - fwdDir * hd),
            project(pCenter + rightDir * hw + fwdDir * hd),
            project(pCenter - rightDir * hw + fwdDir * hd),
        ]
    }

    /// 在桌面操作区域（v ∈ [0.54, 0.96]）扫描高出桌面的前景连通域，返回独立物体包围盒（像素坐标）。
    private static func findForegroundBoxes(
        depthGrid: DeskStudioDepthGrid,
        fgResidualGrid: [Float],
        threshold: Float,
        photoWidth: Int,
        photoHeight: Int
    ) -> [CGRect] {
        let gw = depthGrid.width, gh = depthGrid.height
        let gx0 = Int(Float(gw) * 0.04)
        let gx1 = min(gw - 1, Int(Float(gw) * 0.96))
        let gy0 = Int(Float(gh) * 0.54)
        let gy1 = min(gh - 1, Int(Float(gh) * 0.96))

        var visited = [Bool](repeating: false, count: gw * gh)
        var boxes: [CGRect] = []
        let dirs = [(1, 0), (-1, 0), (0, 1), (0, -1)]

        for y in gy0...gy1 {
            for x in gx0...gx1 {
                let i = y * gw + x
                if visited[i] || fgResidualGrid[i] <= threshold { continue }
                var q: [(Int, Int)] = [(x, y)]
                visited[i] = true
                var head = 0
                var bx0 = x, bx1 = x, by0 = y, by1 = y
                while head < q.count {
                    let (cx, cy) = q[head]; head += 1
                    if cx < bx0 { bx0 = cx }; if cx > bx1 { bx1 = cx }
                    if cy < by0 { by0 = cy }; if cy > by1 { by1 = cy }
                    for (dx, dy) in dirs {
                        let nx = cx + dx, ny = cy + dy
                        if nx < gx0 || nx > gx1 || ny < gy0 || ny > gy1 { continue }
                        let ni = ny * gw + nx
                        if !visited[ni] && fgResidualGrid[ni] > threshold {
                            visited[ni] = true
                            q.append((nx, ny))
                        }
                    }
                }
                if q.count >= 25 {
                    let rect = CGRect(
                        x: CGFloat(bx0) / CGFloat(gw) * CGFloat(photoWidth),
                        y: CGFloat(by0) / CGFloat(gh) * CGFloat(photoHeight),
                        width: CGFloat(bx1 - bx0 + 1) / CGFloat(gw) * CGFloat(photoWidth),
                        height: CGFloat(by1 - by0 + 1) / CGFloat(gh) * CGFloat(photoHeight)
                    )
                    // 排除几乎铺满整张桌面的误检大块
                    if rect.width < CGFloat(photoWidth) * 0.72 && rect.height < CGFloat(photoHeight) * 0.42 {
                        boxes.append(rect)
                    }
                }
            }
        }
        return boxes
    }

    /// 尝试在上半幅画面用 Vision 检测明显显示器区域，用于实拍自动同步壁纸的初始位置（不强行覆盖无显示器照片）。
    private static func detectMonitorQuad(in photo: CGImage, width: Int, height: Int) -> [CGPoint]? {
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: photo, options: [:])
        guard (try? handler.perform([req])) != nil,
              let obs = req.results?.first, !obs.allInstances.isEmpty,
              let pb = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler),
              let cs = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }

        let ci = CIImage(cvPixelBuffer: pb)
        let smallW = 160
        let smallH = max(64, Int((Double(smallW) * Double(height) / Double(max(1, width))).rounded()))
        guard let cg = ciContext.createCGImage(ci, from: ci.extent),
              let bytes = rgbaBytes(of: cg, width: smallW, height: smallH, colorSpace: cs)
        else { return nil }

        var minX = smallW, maxX = -1, minY = smallH, maxY = -1, hits = 0
        for y in 0..<Int(Double(smallH) * 0.62) {
            for x in 0..<smallW where bytes[(y * smallW + x) * 4] > 180 {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
                hits += 1
            }
        }
        guard maxX > minX + 20, maxY > minY + 12 else { return nil }
        let bw = maxX - minX + 1
        let bh = maxY - minY + 1
        let fillRatio = Double(hits) / Double(bw * bh)
        let aspect = (Double(bw) / Double(smallW) * Double(width)) / max(1, Double(bh) / Double(smallH) * Double(height))
        // 显示器应呈高填充率矩形（fillRatio > 0.78）且宽高比合理（1.25 ~ 3.5）
        guard fillRatio > 0.78, aspect >= 1.25, aspect <= 3.5 else { return nil }

        // 略微内缩 1.4% 避开黑色显示边框
        let nx0 = min(1, max(0, (CGFloat(minX) / CGFloat(smallW)) + 0.008))
        let nx1 = min(1, max(0, (CGFloat(maxX + 1) / CGFloat(smallW)) - 0.008))
        let ny0 = min(1, max(0, (CGFloat(minY) / CGFloat(smallH)) + 0.010))
        let ny1 = min(1, max(0, (CGFloat(maxY + 1) / CGFloat(smallH)) - 0.012))
        guard nx1 - nx0 > 0.18, ny1 - ny0 > 0.14 else { return nil }
        return [
            CGPoint(x: nx0, y: ny0),
            CGPoint(x: nx1, y: ny0),
            CGPoint(x: nx1, y: ny1),
            CGPoint(x: nx0, y: ny1),
        ]
    }

    private static func perspectiveWarp(_ image: CGImage, quad: [CGPoint], width: Int, height: Int, colorSpace: CGColorSpace) -> [UInt8]? {
        guard quad.count == 4, let warp = CIFilter(name: "CIPerspectiveTransform") else { return nil }
        warp.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
        warp.setValue(CIVector(x: quad[0].x, y: CGFloat(height) - quad[0].y), forKey: "inputTopLeft")
        warp.setValue(CIVector(x: quad[1].x, y: CGFloat(height) - quad[1].y), forKey: "inputTopRight")
        warp.setValue(CIVector(x: quad[2].x, y: CGFloat(height) - quad[2].y), forKey: "inputBottomRight")
        warp.setValue(CIVector(x: quad[3].x, y: CGFloat(height) - quad[3].y), forKey: "inputBottomLeft")
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let out = warp.outputImage?.cropped(to: rect),
              let cg = ciContext.createCGImage(out, from: rect) else { return nil }
        return rgbaBytes(of: cg, width: width, height: height, colorSpace: colorSpace)
    }

    private static func sampleGrid(_ g: [Float], width: Int, height: Int, u: Float, v: Float) -> Float {
        let fx = min(Float(width - 1), max(0, u * Float(width - 1)))
        let fy = min(Float(height - 1), max(0, v * Float(height - 1)))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(width - 1, x0 + 1), y1 = min(height - 1, y0 + 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        return (g[y0 * width + x0] * (1 - tx) + g[y0 * width + x1] * tx) * (1 - ty)
            + (g[y1 * width + x0] * (1 - tx) + g[y1 * width + x1] * tx) * ty
    }

    private static func rgbaBytes(of image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes : nil
    }

    private static func makeCGImage(bytes: [UInt8], width: Int, height: Int, colorSpace: CGColorSpace) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
