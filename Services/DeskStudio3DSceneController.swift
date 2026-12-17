import Foundation
import SceneKit
import Metal
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - 3D 桌搭空间引擎（SceneKit + Metal PBR）
//
// 真实毫米物理尺度（1 单位 = 1 米，桌面顶面 y = 0）：
// - 房间与三套可切换样板间（胡桃木暖光 / 暗夜赛博 / 极简浅木）
// - 27" 16:9 显示器（屏幕自发光 + 画作主色动态环境补光）
// - 物理毫米尺寸圆角 4mm 桌垫（精确 1:1 UV，无拉伸）
// - 67 键真实立体梯形键帽 65% 机械键盘（支持全键帽连画与单空格键热升华）
// - 人体工学立体无线鼠标、晶透亚克力立牌/手办底座、可投影台灯与绿植
// - 支持 VR 式自由轨道环视、Metal 离屏高清截图与 1:1 物理尺寸 .usdz AR 模型导出

public struct DeskStudio3DSceneSnapshotConfig: Sendable {
    public var matSpec: DeskStudioMatSpec
    public var keycapStyle: DeskStudioKeycapStyle
    public var roomTheme: DeskStudioRoomTheme
    public var ambient: DeskStudioAmbient
    public var hideMat: Bool
    public var hideKeyboard: Bool
    public var hideMouse: Bool
    public var hideFigurine: Bool
    public var selectedProduct: DeskStudioProduct

    public init(
        matSpec: DeskStudioMatSpec = .defaultMM,
        keycapStyle: DeskStudioKeycapStyle = .fullSet,
        roomTheme: DeskStudioRoomTheme = .walnutDusk,
        ambient: DeskStudioAmbient = .evening,
        hideMat: Bool = false,
        hideKeyboard: Bool = false,
        hideMouse: Bool = false,
        hideFigurine: Bool = false,
        selectedProduct: DeskStudioProduct = .mat
    ) {
        self.matSpec = matSpec
        self.keycapStyle = keycapStyle
        self.roomTheme = roomTheme
        self.ambient = ambient
        self.hideMat = hideMat
        self.hideKeyboard = hideKeyboard
        self.hideMouse = hideMouse
        self.hideFigurine = hideFigurine
        self.selectedProduct = selectedProduct
    }
}

@MainActor
public final class DeskStudio3DSceneController {
    public let scene: SCNScene
    public let cameraNode: SCNNode

    public private(set) var currentPose: DeskStudio3DCameraPose
    public var onCameraPoseChanged: ((DeskStudio3DCameraPose, Bool) -> Void)?

    // 核心场景节点
    private let deskTopNode = SCNNode()
    private let roomBackWallNode = SCNNode()
    private let roomLeftWallNode = SCNNode()
    private let roomRightWallNode = SCNNode()
    private let roomFloorNode = SCNNode()
    private let windowGlowNode = SCNNode()

    private let monitorRootNode = SCNNode()
    private let monitorScreenNode = SCNNode()
    private let monitorScreenGlowLight = SCNLight()

    private let matRootNode = SCNNode()
    private let matMeshNode = SCNNode()
    private let matTopMaterial = SCNMaterial()
    private let matEdgeMaterial = SCNMaterial()

    private let keyboardRootNode = SCNNode()
    private let keycapMeshNode = SCNNode()
    private let keycapPrintMaterial = SCNMaterial()
    private let keycapAlphaMaterial = SCNMaterial()
    private let keycapModMaterial = SCNMaterial()
    private let keyboardUnderglowMaterial = SCNMaterial()

    private let mouseRootNode = SCNNode()
    private let figurineRootNode = SCNNode()
    private let figurineArtFrontMaterial = SCNMaterial()
    private let figurineArtBackMaterial = SCNMaterial()
    private let figurineBaseGlowMaterial = SCNMaterial()

    private let lampRootNode = SCNNode()
    private let lampSpotLight = SCNLight()
    private let lampBulbMaterial = SCNMaterial()
    private let keyFillLight = SCNLight()
    private let rimLight = SCNLight()
    private let ambientLight = SCNLight()

    private let plantRootNode = SCNNode()
    private let selectionRingNode = SCNNode()

    // 当前状态缓存，避免重复重建几何
    private var currentMatSpec: DeskStudioMatSpec = .defaultMM
    private var currentKeycapStyle: DeskStudioKeycapStyle = .fullSet
    private var currentRoomTheme: DeskStudioRoomTheme = .walnutDusk
    private var currentAmbient: DeskStudioAmbient = .evening
    private var currentHideMat = false
    private var isUserOrbited = false

    public init() {
        self.scene = SCNScene()
        self.cameraNode = SCNNode()
        self.currentPose = DeskStudio3DCameraPose.preset(for: .panorama, product: .mat, matSpec: .defaultMM)

        configureCamera()
        buildLights()
        buildRoomAndDesk()
        buildMonitor()
        buildMat()
        buildKeyboard()
        buildMouse()
        buildFigurine()
        buildLamp()
        buildPlant()
        buildSelectionRing()

        applyRoomTheme(.walnutDusk, ambient: .evening)
        applyMatSpec(.defaultMM, hideMat: false)
        applyCameraPose(currentPose, animated: false, isUserInteraction: false)
    }

    // MARK: - 外部状态同步 API

    public func applyConfig(_ config: DeskStudio3DSceneSnapshotConfig) {
        if config.roomTheme != currentRoomTheme || config.ambient != currentAmbient {
            applyRoomTheme(config.roomTheme, ambient: config.ambient)
        }
        if config.matSpec != currentMatSpec || config.hideMat != currentHideMat {
            applyMatSpec(config.matSpec, hideMat: config.hideMat)
        }
        if config.keycapStyle != currentKeycapStyle {
            currentKeycapStyle = config.keycapStyle
            rebuildKeycapsGeometry(style: config.keycapStyle)
        }
        matRootNode.isHidden = config.hideMat
        keyboardRootNode.isHidden = config.hideKeyboard
        mouseRootNode.isHidden = config.hideMouse
        figurineRootNode.isHidden = config.hideFigurine
        updateSelectionRing(for: config)
    }

    /// 更新显示器、桌垫、全键帽纹理与动态屏幕环境补光。
    public func updateTextures(
        monitorTexture: CGImage?,
        matTexture: CGImage?,
        keycapTexture: CGImage?,
        figurineImage: CGImage?,
        artworkForGlow: CGImage?
    ) {
        if let monitorTexture {
            // LCD 屏幕用纯自发光呈现准确色彩，避免顶灯叠加漫反射把画面照白过曝。
            monitorScreenNode.geometry?.firstMaterial?.emission.contents = monitorTexture
        }
        if let matTexture {
            matTopMaterial.diffuse.contents = matTexture
        }
        if let keycapTexture {
            keycapPrintMaterial.diffuse.contents = keycapTexture
        }
        if let figurineImage {
            figurineArtFrontMaterial.diffuse.contents = figurineImage
            figurineArtBackMaterial.diffuse.contents = figurineImage
        }
        if let glowSrc = artworkForGlow ?? monitorTexture {
            let c = DeskStudio3DTextures.dominantScreenGlowColor(of: glowSrc)
            monitorScreenGlowLight.color = NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
        }
    }

    // MARK: - 轨道相机控制

    public func setPresetCamera(
        mode: DeskStudioViewingMode,
        product: DeskStudioProduct,
        matSpec: DeskStudioMatSpec,
        animated: Bool = true
    ) {
        let target = DeskStudio3DCameraPose.preset(for: mode, product: product, matSpec: matSpec)
        applyCameraPose(target, animated: animated, isUserInteraction: false)
    }

    public func orbitBy(deltaYaw: Float, deltaPitch: Float) {
        var next = currentPose
        next.yaw += deltaYaw
        next.pitch += deltaPitch
        applyCameraPose(next.clamped(), animated: false, isUserInteraction: true)
    }

    public func zoomBy(factor: Float) {
        var next = currentPose
        next.distance *= factor
        applyCameraPose(next.clamped(), animated: false, isUserInteraction: true)
    }

    public func panBy(deltaRight: Float, deltaUp: Float) {
        let scale = max(0.25, currentPose.distance) * 0.0014
        let cosY = cosf(currentPose.yaw)
        let sinY = sinf(currentPose.yaw)
        var next = currentPose
        next.targetX += (-deltaRight * cosY) * scale
        next.targetZ += (deltaRight * sinY) * scale
        next.targetY += deltaUp * scale
        applyCameraPose(next.clamped(), animated: false, isUserInteraction: true)
    }

    public func applyCameraPose(_ pose: DeskStudio3DCameraPose, animated: Bool, isUserInteraction: Bool) {
        let clamped = pose.clamped()
        currentPose = clamped
        isUserOrbited = isUserInteraction
        let eye = clamped.eyePosition
        let target = SCNVector3(clamped.targetX, clamped.targetY, clamped.targetZ)

        let applyTransform = {
            self.cameraNode.position = SCNVector3(eye.x, eye.y, eye.z)
            self.cameraNode.look(at: target, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
            self.cameraNode.camera?.fieldOfView = clamped.fov
        }

        if animated {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.58
            SCNTransaction.animationTimingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            applyTransform()
            SCNTransaction.commit()
        } else {
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            applyTransform()
            SCNTransaction.commit()
        }

        onCameraPoseChanged?(clamped, isUserInteraction)
    }

    /// 根据 SceneKit 节点链向上查找所属产品类别（供 3D 视口点击拾取）。
    public static func product(for node: SCNNode?) -> DeskStudioProduct? {
        var cursor = node
        while let current = cursor {
            switch current.name {
            case "product.mat": return .mat
            case "product.keycap": return .keycap
            case "product.figurine": return .figurine
            case "product.monitor": return .monitor
            default: cursor = current.parent
            }
        }
        return nil
    }

    // MARK: - 离屏 Metal 高清快照（支持导出与离线回归）

    public func renderSnapshot(
        width: Int = 1672,
        height: Int = 941,
        antialiasing: SCNAntialiasingMode = .multisampling4X
    ) -> CGImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        renderer.autoenablesDefaultLighting = false
        let image = renderer.snapshot(
            atTime: 0,
            with: CGSize(width: width, height: height),
            antialiasingMode: antialiasing
        )
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    // MARK: - 1:1 物理尺寸 AR 模型 (.usdz) 导出

    /// 导出 1:1 真实毫米比例的定制桌垫 .usdz 模型（内嵌高分辨率印花与锁边材质），
    /// 支持 macOS 快速查看及 AirDrop 至 iPhone AR Quick Look 实景摆放到真实书桌。
    public nonisolated static func exportMatARModel(
        to destinationURL: URL,
        spec: DeskStudioMatSpec,
        artwork: CGImage,
        composition: DeskStudioComposition
    ) throws {
        let texW = 2048
        let texH = max(256, Int((CGFloat(texW) / spec.aspect).rounded()))
        guard let matTexture = DeskStudioPrintComposer.flatMatTexture(
            artwork: artwork,
            composition: composition,
            width: texW,
            height: min(texH, 2048),
            includeEdgeFinish: true
        ) else {
            throw DeskStudioExportError.encodingFailed
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("waifux-ar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let topPNG = tempDir.appendingPathComponent("mat_top.png")
        let edgePNG = tempDir.appendingPathComponent("mat_edge.png")
        try DeskStudioPrintComposer.writePNG(image: matTexture, dpi: nil, to: topPNG)
        try DeskStudioPrintComposer.writePNG(image: DeskStudio3DTextures.matStitchedEdgeTexture(), dpi: nil, to: edgePNG)

        let exportScene = SCNScene()
        let w = Float(spec.widthMM) / 1000.0
        let d = Float(spec.heightMM) / 1000.0
        let t = max(0.002, Float(spec.thicknessMM) / 1000.0)
        let geom = makeDeskMatGeometry(width: w, depth: d, thickness: t, cornerRadius: min(0.016, min(w, d) * 0.06))

        let topMat = SCNMaterial()
        topMat.lightingModel = .physicallyBased
        topMat.diffuse.contents = topPNG
        topMat.roughness.contents = 0.82
        topMat.metalness.contents = 0.0

        let edgeMat = SCNMaterial()
        edgeMat.lightingModel = .physicallyBased
        edgeMat.diffuse.contents = edgePNG
        edgeMat.roughness.contents = 0.90
        edgeMat.metalness.contents = 0.0
        edgeMat.diffuse.wrapS = .repeat
        edgeMat.diffuse.wrapT = .repeat

        geom.materials = [topMat, edgeMat]
        let node = SCNNode(geometry: geom)
        node.name = "WaifuXDeskMat_\(spec.widthMM)x\(spec.heightMM)mm"
        exportScene.rootNode.addChildNode(node)

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        let ok = exportScene.write(to: destinationURL, options: nil, delegate: nil, progressHandler: nil)
        guard ok, FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw DeskStudioExportError.encodingFailed
        }
    }

    // MARK: - 场景搭建：相机与灯光

    private func configureCamera() {
        let cam = SCNCamera()
        cam.fieldOfView = 38
        cam.zNear = 0.02
        cam.zFar = 16.0
        cam.wantsHDR = true
        cam.exposureOffset = 0.0
        cam.minimumExposure = -1.0
        cam.maximumExposure = 1.0
        cam.bloomIntensity = 0.03
        cam.bloomThreshold = 1.25
        cam.bloomBlurRadius = 4.0
        cam.wantsExposureAdaptation = false
        cameraNode.camera = cam
        cameraNode.name = "mainCamera"
        scene.rootNode.addChildNode(cameraNode)
    }

    private func buildLights() {
        // 1) 柔和环境底光
        ambientLight.type = .ambient
        ambientLight.intensity = 90
        let ambientNode = SCNNode()
        ambientNode.light = ambientLight
        scene.rootNode.addChildNode(ambientNode)

        // 2) 主方向柔光（模拟右侧窗光 / 顶柔光箱，均匀照亮整张桌垫与键帽，带清晰柔和阴影）
        keyFillLight.type = .directional
        keyFillLight.intensity = 380
        keyFillLight.castsShadow = true
        keyFillLight.shadowMode = .deferred
        keyFillLight.shadowColor = NSColor(white: 0, alpha: 0.42)
        keyFillLight.shadowRadius = 4.5
        keyFillLight.shadowSampleCount = 12
        keyFillLight.shadowMapSize = CGSize(width: 2048, height: 2048)
        keyFillLight.zNear = 0.2
        keyFillLight.zFar = 5.0
        keyFillLight.orthographicScale = 1.15
        let keyNode = SCNNode()
        keyNode.light = keyFillLight
        keyNode.position = SCNVector3(1.1, 1.45, 0.90)
        keyNode.look(at: SCNVector3(0, 0.04, 0.05))
        scene.rootNode.addChildNode(keyNode)

        // 3) 左侧台灯暖色聚光（近距离桌面尺度真实流明 + 宽柔光锥，自然铺洒暖调绝不过曝）
        lampSpotLight.type = .spot
        lampSpotLight.intensity = 3.8
        lampSpotLight.spotInnerAngle = 14
        lampSpotLight.spotOuterAngle = 118
        lampSpotLight.attenuationStartDistance = 0.25
        lampSpotLight.attenuationEndDistance = 2.4
        lampSpotLight.attenuationFalloffExponent = 1.0
        lampSpotLight.castsShadow = true
        lampSpotLight.shadowMode = .deferred
        lampSpotLight.shadowColor = NSColor(white: 0, alpha: 0.34)
        lampSpotLight.shadowRadius = 7.5
        lampSpotLight.shadowSampleCount = 12
        lampSpotLight.shadowMapSize = CGSize(width: 1024, height: 1024)
        let spotNode = SCNNode()
        spotNode.light = lampSpotLight
        spotNode.position = SCNVector3(DeskStudio3DLayout.lampBaseX + 0.14, 0.42, DeskStudio3DLayout.lampBaseZ + 0.13)
        spotNode.look(at: SCNVector3(-0.08, 0.0, 0.12))
        scene.rootNode.addChildNode(spotNode)

        // 4) 远处冷调辅助补光（方向光不产生墙面死光斑，给暗面和金属边缘留层次）
        rimLight.type = .directional
        rimLight.intensity = 110
        let rimNode = SCNNode()
        rimNode.light = rimLight
        rimNode.position = SCNVector3(-1.2, 0.95, 0.55)
        rimNode.look(at: SCNVector3(0, 0.12, 0))
        scene.rootNode.addChildNode(rimNode)
    }

    // MARK: - 场景搭建：房间与书桌

    private func buildRoomAndDesk() {
        // 实木桌面（1.44 × 0.72 × 0.034 m，顶面正好落在 y = 0）
        let deskGeo = SCNBox(
            width: CGFloat(DeskStudio3DLayout.deskWidth),
            height: CGFloat(DeskStudio3DLayout.deskThickness),
            length: CGFloat(DeskStudio3DLayout.deskDepth),
            chamferRadius: 0.004
        )
        let deskMat = SCNMaterial()
        deskMat.lightingModel = .physicallyBased
        deskMat.metalness.contents = 0.04
        deskMat.diffuse.wrapS = .repeat
        deskMat.diffuse.wrapT = .repeat
        deskMat.roughness.wrapS = .repeat
        deskMat.roughness.wrapT = .repeat
        deskMat.normal.wrapS = .repeat
        deskMat.normal.wrapT = .repeat
        deskMat.normal.intensity = 0.55
        deskGeo.materials = [deskMat]

        deskTopNode.geometry = deskGeo
        deskTopNode.position = SCNVector3(0, -DeskStudio3DLayout.deskThickness * 0.5, 0)
        scene.rootNode.addChildNode(deskTopNode)

        // 极简哑光黑金属桌腿与下方横梁
        let legMat = SCNMaterial()
        legMat.lightingModel = .physicallyBased
        legMat.diffuse.contents = NSColor(srgbRed: 0.10, green: 0.105, blue: 0.12, alpha: 1)
        legMat.roughness.contents = 0.42
        legMat.metalness.contents = 0.78

        let legHeight = CGFloat(abs(DeskStudio3DLayout.floorY) - DeskStudio3DLayout.deskThickness)
        let legY = -DeskStudio3DLayout.deskThickness - Float(legHeight) * 0.5
        for sideX in [-0.62 as Float, 0.62 as Float] {
            for sideZ in [-0.26 as Float, 0.24 as Float] {
                let leg = SCNBox(width: 0.036, height: legHeight, length: 0.036, chamferRadius: 0.004)
                leg.materials = [legMat]
                let legNode = SCNNode(geometry: leg)
                legNode.position = SCNVector3(sideX, legY, sideZ)
                scene.rootNode.addChildNode(legNode)
            }
            // 侧面底脚横杆
            let foot = SCNBox(width: 0.040, height: 0.022, length: 0.56, chamferRadius: 0.004)
            foot.materials = [legMat]
            let footNode = SCNNode(geometry: foot)
            footNode.position = SCNVector3(sideX, DeskStudio3DLayout.floorY + 0.011, -0.01)
            scene.rootNode.addChildNode(footNode)
        }
        // 后部桌下走线槽
        let beam = SCNBox(width: 1.24, height: 0.045, length: 0.035, chamferRadius: 0.004)
        beam.materials = [legMat]
        let beamNode = SCNNode(geometry: beam)
        beamNode.position = SCNVector3(0, -DeskStudio3DLayout.deskThickness - 0.035, -0.25)
        scene.rootNode.addChildNode(beamNode)

        // 房间四壁与地板（360° 环视不露黑洞）
        let wallMat = SCNMaterial()
        wallMat.lightingModel = .physicallyBased
        wallMat.roughness.contents = 0.88
        wallMat.metalness.contents = 0.0

        let backWall = SCNPlane(width: 5.4, height: 2.8)
        backWall.materials = [wallMat]
        roomBackWallNode.geometry = backWall
        roomBackWallNode.position = SCNVector3(0, 0.65, DeskStudio3DLayout.backWallZ - 0.04)
        scene.rootNode.addChildNode(roomBackWallNode)

        let leftWall = SCNPlane(width: 4.8, height: 2.8)
        leftWall.materials = [wallMat]
        roomLeftWallNode.geometry = leftWall
        roomLeftWallNode.eulerAngles = SCNVector3(0, Float.pi / 2, 0)
        roomLeftWallNode.position = SCNVector3(-1.85, 0.65, 0.8)
        scene.rootNode.addChildNode(roomLeftWallNode)

        let rightWall = SCNPlane(width: 4.8, height: 2.8)
        rightWall.materials = [wallMat]
        roomRightWallNode.geometry = rightWall
        roomRightWallNode.eulerAngles = SCNVector3(0, -Float.pi / 2, 0)
        roomRightWallNode.position = SCNVector3(1.85, 0.65, 0.8)
        scene.rootNode.addChildNode(roomRightWallNode)

        // 右侧氛围窗光灯板（营造真实书房侧窗透光层次）
        let winGeo = SCNPlane(width: 1.45, height: 1.35)
        let winMat = SCNMaterial()
        winMat.lightingModel = .physicallyBased
        winMat.roughness.contents = 0.25
        winGeo.materials = [winMat]
        windowGlowNode.geometry = winGeo
        windowGlowNode.eulerAngles = SCNVector3(0, -Float.pi / 2, 0)
        windowGlowNode.position = SCNVector3(1.83, 0.60, 0.05)
        scene.rootNode.addChildNode(windowGlowNode)

        let floorGeo = SCNPlane(width: 5.4, height: 5.0)
        let floorMat = SCNMaterial()
        floorMat.lightingModel = .physicallyBased
        floorMat.roughness.contents = 0.78
        floorGeo.materials = [floorMat]
        roomFloorNode.geometry = floorGeo
        roomFloorNode.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
        roomFloorNode.position = SCNVector3(0, DeskStudio3DLayout.floorY, 0.9)
        scene.rootNode.addChildNode(roomFloorNode)
    }

    // MARK: - 场景搭建：27" Studio Display 显示器

    private func buildMonitor() {
        monitorRootNode.name = "product.monitor"

        let screenW = CGFloat(DeskStudio3DLayout.monitorScreenWidth)
        let screenH = CGFloat(DeskStudio3DLayout.monitorScreenHeight)
        let bezelW = screenW + 0.022
        let bezelH = screenH + 0.024

        let alumMat = SCNMaterial()
        alumMat.lightingModel = .physicallyBased
        alumMat.diffuse.contents = NSColor(srgbRed: 0.74, green: 0.76, blue: 0.79, alpha: 1)
        alumMat.metalness.contents = 0.86
        alumMat.roughness.contents = 0.26

        let darkGlassMat = SCNMaterial()
        darkGlassMat.lightingModel = .physicallyBased
        darkGlassMat.diffuse.contents = NSColor(srgbRed: 0.04, green: 0.045, blue: 0.055, alpha: 1)
        darkGlassMat.metalness.contents = 0.12
        darkGlassMat.roughness.contents = 0.08

        // 机身背壳（阳极氧化铝）
        let chassis = SCNBox(width: bezelW, height: bezelH, length: 0.017, chamferRadius: 0.005)
        chassis.materials = [alumMat]
        let chassisNode = SCNNode(geometry: chassis)
        chassisNode.position = SCNVector3(0, DeskStudio3DLayout.monitorCenterY, DeskStudio3DLayout.monitorCenterZ - 0.009)
        monitorRootNode.addChildNode(chassisNode)

        // 正面窄边框深色玻璃面板
        let frontPanel = SCNBox(width: bezelW - 0.002, height: bezelH - 0.002, length: 0.003, chamferRadius: 0.001)
        frontPanel.materials = [darkGlassMat]
        let frontNode = SCNNode(geometry: frontPanel)
        frontNode.position = SCNVector3(0, DeskStudio3DLayout.monitorCenterY, DeskStudio3DLayout.monitorCenterZ - 0.0005)
        monitorRootNode.addChildNode(frontNode)

        // 活跃画面平面（黑底抗反光面板 + 自发光壁纸，既保留细腻边缘反光又不产生中心灯泡光斑）
        let screenPlane = SCNPlane(width: screenW, height: screenH)
        let screenMat = SCNMaterial()
        screenMat.lightingModel = .physicallyBased
        screenMat.diffuse.contents = NSColor(srgbRed: 0.02, green: 0.025, blue: 0.032, alpha: 1)
        screenMat.emission.contents = NSColor(srgbRed: 0.14, green: 0.20, blue: 0.30, alpha: 1)
        screenMat.emission.intensity = 0.88
        screenMat.roughness.contents = 0.38
        screenMat.metalness.contents = 0.02
        screenPlane.materials = [screenMat]

        monitorScreenNode.geometry = screenPlane
        monitorScreenNode.position = SCNVector3(0, DeskStudio3DLayout.monitorCenterY, DeskStudio3DLayout.monitorCenterZ + 0.0014)
        monitorRootNode.addChildNode(monitorScreenNode)

        // L 型精工铝制支架
        let neck = SCNBox(width: 0.082, height: 0.255, length: 0.010, chamferRadius: 0.003)
        neck.materials = [alumMat]
        let neckNode = SCNNode(geometry: neck)
        neckNode.position = SCNVector3(0, 0.132, DeskStudio3DLayout.monitorCenterZ - 0.042)
        neckNode.eulerAngles = SCNVector3(0.11, 0, 0)
        monitorRootNode.addChildNode(neckNode)

        let hinge = SCNBox(width: 0.082, height: 0.042, length: 0.036, chamferRadius: 0.004)
        hinge.materials = [alumMat]
        let hingeNode = SCNNode(geometry: hinge)
        hingeNode.position = SCNVector3(0, 0.255, DeskStudio3DLayout.monitorCenterZ - 0.025)
        monitorRootNode.addChildNode(hingeNode)

        let foot = SCNBox(width: 0.205, height: 0.007, length: 0.155, chamferRadius: 0.0035)
        foot.materials = [alumMat]
        let footNode = SCNNode(geometry: foot)
        footNode.position = SCNVector3(0, 0.0035, DeskStudio3DLayout.monitorCenterZ - 0.012)
        monitorRootNode.addChildNode(footNode)

        // 屏幕动态主色环境补光（轻柔漫射壁纸主色到桌面与键帽，绝不打出白斑）
        monitorScreenGlowLight.type = .spot
        monitorScreenGlowLight.intensity = 0.9
        monitorScreenGlowLight.spotInnerAngle = 55
        monitorScreenGlowLight.spotOuterAngle = 135
        monitorScreenGlowLight.attenuationStartDistance = 0.25
        monitorScreenGlowLight.attenuationEndDistance = 1.25
        monitorScreenGlowLight.attenuationFalloffExponent = 1.0
        monitorScreenGlowLight.color = NSColor(srgbRed: 0.65, green: 0.78, blue: 1.0, alpha: 1)
        let glowNode = SCNNode()
        glowNode.light = monitorScreenGlowLight
        glowNode.position = SCNVector3(0, 0.24, DeskStudio3DLayout.monitorCenterZ + 0.05)
        glowNode.look(at: SCNVector3(0, 0.0, 0.14))
        monitorRootNode.addChildNode(glowNode)

        scene.rootNode.addChildNode(monitorRootNode)
    }

    // MARK: - 场景搭建：物理尺寸圆角锁边桌垫

    private func buildMat() {
        matRootNode.name = "product.mat"

        matTopMaterial.lightingModel = .physicallyBased
        matTopMaterial.roughness.contents = 0.80
        matTopMaterial.metalness.contents = 0.0
        matTopMaterial.normal.contents = DeskStudio3DTextures.matFabricNormalMap()
        matTopMaterial.normal.wrapS = .repeat
        matTopMaterial.normal.wrapT = .repeat
        matTopMaterial.normal.intensity = 0.28
        matTopMaterial.normal.contentsTransform = SCNMatrix4MakeScale(44, 20, 1)

        matEdgeMaterial.lightingModel = .physicallyBased
        matEdgeMaterial.diffuse.contents = DeskStudio3DTextures.matStitchedEdgeTexture()
        matEdgeMaterial.diffuse.wrapS = .repeat
        matEdgeMaterial.diffuse.wrapT = .repeat
        matEdgeMaterial.diffuse.contentsTransform = SCNMatrix4MakeScale(24, 1, 1)
        matEdgeMaterial.roughness.contents = 0.90
        matEdgeMaterial.metalness.contents = 0.0

        matRootNode.addChildNode(matMeshNode)
        scene.rootNode.addChildNode(matRootNode)
    }

    private func applyMatSpec(_ spec: DeskStudioMatSpec, hideMat: Bool) {
        currentMatSpec = spec
        currentHideMat = hideMat
        let placement = DeskStudio3DLayout.matPlacement(for: spec)

        let cornerRadius = min(0.016, min(placement.widthM, placement.depthM) * 0.06)
        let geom = Self.makeDeskMatGeometry(
            width: placement.widthM,
            depth: placement.depthM,
            thickness: placement.thicknessM,
            cornerRadius: cornerRadius
        )
        matTopMaterial.normal.contentsTransform = SCNMatrix4MakeScale(
            CGFloat(placement.widthM * 48),
            CGFloat(placement.depthM * 48),
            1
        )
        geom.materials = [matTopMaterial, matEdgeMaterial]
        matMeshNode.geometry = geom
        matRootNode.position = SCNVector3(placement.centerX, 0.0002, placement.centerZ)

        // 实时重算键盘 / 鼠标 / 摆件落地 Y 高度：压在桌垫上自动抬高 4mm，不在桌垫上稳落木桌，绝不穿模。
        updatePropHeights(matSpec: spec, hideMat: hideMat)
    }

    private func updatePropHeights(matSpec: DeskStudioMatSpec, hideMat: Bool) {
        let kbY = DeskStudio3DLayout.surfaceY(
            x: DeskStudio3DLayout.keyboardCenterX,
            z: DeskStudio3DLayout.keyboardCenterZ,
            matSpec: matSpec,
            hideMat: hideMat
        )
        keyboardRootNode.position = SCNVector3(DeskStudio3DLayout.keyboardCenterX, kbY, DeskStudio3DLayout.keyboardCenterZ)

        let msY = DeskStudio3DLayout.surfaceY(
            x: DeskStudio3DLayout.mouseCenterX,
            z: DeskStudio3DLayout.mouseCenterZ,
            matSpec: matSpec,
            hideMat: hideMat
        )
        mouseRootNode.position = SCNVector3(DeskStudio3DLayout.mouseCenterX, msY, DeskStudio3DLayout.mouseCenterZ)

        let figY = DeskStudio3DLayout.surfaceY(
            x: DeskStudio3DLayout.figurineCenterX,
            z: DeskStudio3DLayout.figurineCenterZ,
            matSpec: matSpec,
            hideMat: hideMat
        )
        figurineRootNode.position = SCNVector3(DeskStudio3DLayout.figurineCenterX, figY, DeskStudio3DLayout.figurineCenterZ)
    }

    // MARK: - 场景搭建：67 键真实立体机械键盘

    private func buildKeyboard() {
        keyboardRootNode.name = "product.keycap"

        // 6° 人体工学坡度外壳容器
        let tiltedFrame = SCNNode()
        tiltedFrame.position = SCNVector3(0, 0.011, 0)
        tiltedFrame.eulerAngles = SCNVector3(0.095, 0, 0) // 后高前低（向观察者 +Z 略倾）
        keyboardRootNode.addChildNode(tiltedFrame)

        let caseW = CGFloat(DeskStudio3DLayout.keyboardWidth)
        let caseD = CGFloat(DeskStudio3DLayout.keyboardDepth)
        let caseH: CGFloat = 0.016

        let caseMat = SCNMaterial()
        caseMat.lightingModel = .physicallyBased
        caseMat.diffuse.contents = NSColor(srgbRed: 0.11, green: 0.12, blue: 0.145, alpha: 1)
        caseMat.metalness.contents = 0.72
        caseMat.roughness.contents = 0.34

        let caseGeo = SCNBox(width: caseW, height: caseH, length: caseD, chamferRadius: 0.0032)
        caseGeo.materials = [caseMat]
        let caseNode = SCNNode(geometry: caseGeo)
        tiltedFrame.addChildNode(caseNode)

        // 内部深黑定位板（让键缝阴影更有纵深感）
        let plateMat = SCNMaterial()
        plateMat.lightingModel = .physicallyBased
        plateMat.diffuse.contents = NSColor(srgbRed: 0.04, green: 0.045, blue: 0.055, alpha: 1)
        plateMat.roughness.contents = 0.65
        let plateGeo = SCNBox(width: caseW - 0.012, height: 0.002, length: caseD - 0.012, chamferRadius: 0.0008)
        plateGeo.materials = [plateMat]
        let plateNode = SCNNode(geometry: plateGeo)
        plateNode.position = SCNVector3(0, Float(caseH) * 0.5 + 0.0003, 0)
        tiltedFrame.addChildNode(plateNode)

        // 键盘后沿极细氛围灯条
        keyboardUnderglowMaterial.lightingModel = .physicallyBased
        keyboardUnderglowMaterial.diffuse.contents = NSColor(srgbRed: 0.65, green: 0.82, blue: 1.0, alpha: 1)
        keyboardUnderglowMaterial.emission.contents = NSColor(srgbRed: 0.52, green: 0.75, blue: 1.0, alpha: 1)
        keyboardUnderglowMaterial.emission.intensity = 0.45
        let stripGeo = SCNBox(width: caseW - 0.024, height: 0.0022, length: 0.003, chamferRadius: 0.001)
        stripGeo.materials = [keyboardUnderglowMaterial]
        let stripNode = SCNNode(geometry: stripGeo)
        stripNode.position = SCNVector3(0, -0.003, -Float(caseD) * 0.5 - 0.0005)
        tiltedFrame.addChildNode(stripNode)

        // 键帽 PBR 材质（PBT 微磨砂手感）
        keycapPrintMaterial.lightingModel = .physicallyBased
        keycapPrintMaterial.diffuse.contents = NSColor(srgbRed: 0.88, green: 0.87, blue: 0.85, alpha: 1)
        keycapPrintMaterial.roughness.contents = 0.62
        keycapPrintMaterial.metalness.contents = 0.0

        keycapAlphaMaterial.lightingModel = .physicallyBased
        keycapAlphaMaterial.diffuse.contents = NSColor(srgbRed: 0.90, green: 0.885, blue: 0.85, alpha: 1)
        keycapAlphaMaterial.roughness.contents = 0.64
        keycapAlphaMaterial.metalness.contents = 0.0

        keycapModMaterial.lightingModel = .physicallyBased
        keycapModMaterial.diffuse.contents = NSColor(srgbRed: 0.16, green: 0.21, blue: 0.30, alpha: 1)
        keycapModMaterial.roughness.contents = 0.60
        keycapModMaterial.metalness.contents = 0.0

        keycapMeshNode.position = SCNVector3(0, Float(caseH) * 0.5 + 0.001, 0)
        tiltedFrame.addChildNode(keycapMeshNode)

        rebuildKeycapsGeometry(style: .fullSet)
        scene.rootNode.addChildNode(keyboardRootNode)
    }

    private func rebuildKeycapsGeometry(style: DeskStudioKeycapStyle) {
        let geom = Self.make67KeycapGeometry(style: style)
        geom.materials = [keycapPrintMaterial, keycapAlphaMaterial, keycapModMaterial]
        keycapMeshNode.geometry = geom
    }

    // MARK: - 场景搭建：人体工学无线鼠标

    private func buildMouse() {
        mouseRootNode.name = "product.mat" // 点鼠标默认落到鼠标垫/桌垫体验更顺手

        let bodyGeo = Self.makeErgonomicMouseGeometry()
        let bodyMat = SCNMaterial()
        bodyMat.lightingModel = .physicallyBased
        bodyMat.diffuse.contents = NSColor(srgbRed: 0.13, green: 0.14, blue: 0.165, alpha: 1)
        bodyMat.roughness.contents = 0.48
        bodyMat.metalness.contents = 0.08
        bodyGeo.materials = [bodyMat]
        let bodyNode = SCNNode(geometry: bodyGeo)
        mouseRootNode.addChildNode(bodyNode)

        // 精工铝制滚轮
        let wheelMat = SCNMaterial()
        wheelMat.lightingModel = .physicallyBased
        wheelMat.diffuse.contents = NSColor(srgbRed: 0.66, green: 0.69, blue: 0.74, alpha: 1)
        wheelMat.metalness.contents = 0.88
        wheelMat.roughness.contents = 0.28
        let wheelGeo = SCNCylinder(radius: 0.0085, height: 0.0072)
        wheelGeo.materials = [wheelMat]
        let wheelNode = SCNNode(geometry: wheelGeo)
        wheelNode.eulerAngles = SCNVector3(0, 0, Float.pi / 2)
        wheelNode.position = SCNVector3(0, 0.0235, -0.028)
        mouseRootNode.addChildNode(wheelNode)

        // 左右键微细分割线（贴合鼠标前半拱面，不探出前端）
        let seamMat = SCNMaterial()
        seamMat.lightingModel = .physicallyBased
        seamMat.diffuse.contents = NSColor(white: 0.03, alpha: 1)
        let seamGeo = SCNBox(width: 0.0012, height: 0.0012, length: 0.020, chamferRadius: 0)
        seamGeo.materials = [seamMat]
        let seamNode = SCNNode(geometry: seamGeo)
        seamNode.position = SCNVector3(0, 0.0235, -0.028)
        seamNode.eulerAngles = SCNVector3(0.32, 0, 0)
        mouseRootNode.addChildNode(seamNode)

        // 柔和电量指示灯点
        let ledGeo = SCNSphere(radius: 0.0016)
        let ledMat = SCNMaterial()
        ledMat.lightingModel = .physicallyBased
        ledMat.emission.contents = NSColor(srgbRed: 0.45, green: 0.82, blue: 1.0, alpha: 1)
        ledMat.emission.intensity = 0.9
        ledGeo.materials = [ledMat]
        let ledNode = SCNNode(geometry: ledGeo)
        ledNode.position = SCNVector3(0, 0.0315, -0.012)
        mouseRootNode.addChildNode(ledNode)

        scene.rootNode.addChildNode(mouseRootNode)
    }

    // MARK: - 场景搭建：3D 晶透亚克力立牌 / 摆件底座

    private func buildFigurine() {
        figurineRootNode.name = "product.figurine"
        // 微微朝向书桌正前方观察者
        figurineRootNode.eulerAngles = SCNVector3(0, 0.34, 0)

        // 1) 胡桃木 + 拉丝黄铜圆底座
        let baseWoodMat = SCNMaterial()
        baseWoodMat.lightingModel = .physicallyBased
        baseWoodMat.diffuse.contents = NSColor(srgbRed: 0.16, green: 0.12, blue: 0.10, alpha: 1)
        baseWoodMat.roughness.contents = 0.46
        baseWoodMat.metalness.contents = 0.06

        let brassMat = SCNMaterial()
        brassMat.lightingModel = .physicallyBased
        brassMat.diffuse.contents = NSColor(srgbRed: 0.80, green: 0.64, blue: 0.38, alpha: 1)
        brassMat.metalness.contents = 0.88
        brassMat.roughness.contents = 0.28

        let baseCyl = SCNCylinder(radius: 0.044, height: 0.011)
        baseCyl.radialSegmentCount = 40
        baseCyl.materials = [baseWoodMat]
        let baseNode = SCNNode(geometry: baseCyl)
        baseNode.position = SCNVector3(0, 0.0055, 0)
        figurineRootNode.addChildNode(baseNode)

        let brassRim = SCNTorus(ringRadius: 0.0435, pipeRadius: 0.0018)
        brassRim.materials = [brassMat]
        let brassRimNode = SCNNode(geometry: brassRim)
        brassRimNode.position = SCNVector3(0, 0.0108, 0)
        figurineRootNode.addChildNode(brassRimNode)

        // 底座柔和暖色微光环
        figurineBaseGlowMaterial.lightingModel = .physicallyBased
        figurineBaseGlowMaterial.diffuse.contents = NSColor(srgbRed: 0.24, green: 0.19, blue: 0.15, alpha: 1)
        figurineBaseGlowMaterial.emission.contents = NSColor(srgbRed: 1.0, green: 0.76, blue: 0.44, alpha: 1)
        figurineBaseGlowMaterial.emission.intensity = 0.12
        let glowRing = SCNCylinder(radius: 0.034, height: 0.002)
        glowRing.materials = [figurineBaseGlowMaterial]
        let glowRingNode = SCNNode(geometry: glowRing)
        glowRingNode.position = SCNVector3(0, 0.0112, 0)
        figurineRootNode.addChildNode(glowRingNode)

        // 2) 5mm 厚晶透亚克力立牌外框（极低透明雾感 + 清晰玻璃折射高光，不发白遮挡立绘）
        let acrylicMat = SCNMaterial()
        acrylicMat.lightingModel = .physicallyBased
        acrylicMat.diffuse.contents = NSColor(srgbRed: 0.72, green: 0.86, blue: 1.0, alpha: 0.09)
        acrylicMat.roughness.contents = 0.05
        acrylicMat.metalness.contents = 0.05
        acrylicMat.transparency = 0.14
        acrylicMat.fresnelExponent = 3.0
        acrylicMat.isDoubleSided = false
        acrylicMat.writesToDepthBuffer = false

        let slabW: CGFloat = 0.090
        let slabH: CGFloat = 0.112
        let slabGeo = SCNBox(width: slabW, height: slabH, length: 0.0055, chamferRadius: 0.0018)
        slabGeo.materials = [acrylicMat]
        let slabNode = SCNNode(geometry: slabGeo)
        slabNode.position = SCNVector3(0, 0.011 + Float(slabH) * 0.5, 0)
        slabNode.castsShadow = false
        slabNode.renderingOrder = 20
        figurineRootNode.addChildNode(slabNode)

        // 3) 内部双面高清立牌夹层画（figurine_cutout.png，稳落底座上沿）
        let artW: CGFloat = 0.082
        let artH: CGFloat = 0.102
        figurineArtFrontMaterial.lightingModel = .physicallyBased
        figurineArtFrontMaterial.roughness.contents = 0.48
        figurineArtFrontMaterial.metalness.contents = 0.0
        figurineArtFrontMaterial.transparencyMode = .aOne
        figurineArtFrontMaterial.isDoubleSided = false

        figurineArtBackMaterial.lightingModel = .physicallyBased
        figurineArtBackMaterial.roughness.contents = 0.48
        figurineArtBackMaterial.metalness.contents = 0.0
        figurineArtBackMaterial.transparencyMode = .aOne
        figurineArtBackMaterial.isDoubleSided = false

        let frontPlane = SCNPlane(width: artW, height: artH)
        frontPlane.materials = [figurineArtFrontMaterial]
        let frontArtNode = SCNNode(geometry: frontPlane)
        frontArtNode.position = SCNVector3(0, 0.008 + Float(artH) * 0.5, 0.0005)
        frontArtNode.renderingOrder = 10
        figurineRootNode.addChildNode(frontArtNode)

        let backPlane = SCNPlane(width: artW, height: artH)
        backPlane.materials = [figurineArtBackMaterial]
        let backArtNode = SCNNode(geometry: backPlane)
        backArtNode.eulerAngles = SCNVector3(0, Float.pi, 0)
        backArtNode.position = SCNVector3(0, 0.008 + Float(artH) * 0.5, -0.0005)
        backArtNode.renderingOrder = 10
        figurineRootNode.addChildNode(backArtNode)

        scene.rootNode.addChildNode(figurineRootNode)
    }

    // MARK: - 场景搭建：架构师台灯与绿植

    private func buildLamp() {
        lampRootNode.position = SCNVector3(DeskStudio3DLayout.lampBaseX, 0, DeskStudio3DLayout.lampBaseZ)

        let blackMetal = SCNMaterial()
        blackMetal.lightingModel = .physicallyBased
        blackMetal.diffuse.contents = NSColor(srgbRed: 0.09, green: 0.095, blue: 0.11, alpha: 1)
        blackMetal.metalness.contents = 0.72
        blackMetal.roughness.contents = 0.36

        let brassMat = SCNMaterial()
        brassMat.lightingModel = .physicallyBased
        brassMat.diffuse.contents = NSColor(srgbRed: 0.82, green: 0.66, blue: 0.40, alpha: 1)
        brassMat.metalness.contents = 0.90
        brassMat.roughness.contents = 0.26

        // 底座
        let base = SCNCylinder(radius: 0.068, height: 0.014)
        base.radialSegmentCount = 36
        base.materials = [blackMetal]
        let baseNode = SCNNode(geometry: base)
        baseNode.position = SCNVector3(0, 0.007, 0)
        lampRootNode.addChildNode(baseNode)

        // 下支臂
        let lowerArm = SCNCylinder(radius: 0.006, height: 0.28)
        lowerArm.materials = [blackMetal]
        let lowerNode = SCNNode(geometry: lowerArm)
        lowerNode.position = SCNVector3(-0.025, 0.145, -0.02)
        lowerNode.eulerAngles = SCNVector3(0.14, 0, 0.18)
        lampRootNode.addChildNode(lowerNode)

        // 黄铜关节
        let joint = SCNSphere(radius: 0.011)
        joint.materials = [brassMat]
        let jointNode = SCNNode(geometry: joint)
        jointNode.position = SCNVector3(-0.050, 0.28, -0.04)
        lampRootNode.addChildNode(jointNode)

        // 上支臂
        let upperArm = SCNCylinder(radius: 0.0055, height: 0.25)
        upperArm.materials = [brassMat]
        let upperNode = SCNNode(geometry: upperArm)
        upperNode.position = SCNVector3(0.035, 0.37, 0.035)
        upperNode.eulerAngles = SCNVector3(0.56, 0, -0.68)
        lampRootNode.addChildNode(upperNode)

        // 锥形灯罩
        let shade = SCNCone(topRadius: 0.026, bottomRadius: 0.072, height: 0.105)
        shade.radialSegmentCount = 36
        let shadeInside = SCNMaterial()
        shadeInside.lightingModel = .physicallyBased
        shadeInside.diffuse.contents = NSColor(srgbRed: 0.95, green: 0.85, blue: 0.68, alpha: 1)
        shadeInside.emission.contents = NSColor(srgbRed: 1.0, green: 0.78, blue: 0.45, alpha: 1)
        shadeInside.emission.intensity = 0.55
        shadeInside.isDoubleSided = true
        blackMetal.isDoubleSided = true
        shade.materials = [blackMetal]
        let shadeNode = SCNNode(geometry: shade)
        shadeNode.position = SCNVector3(0.13, 0.43, 0.12)
        shadeNode.eulerAngles = SCNVector3(0.24, 0, 0.44)
        lampRootNode.addChildNode(shadeNode)

        // 发光灯泡
        lampBulbMaterial.lightingModel = .physicallyBased
        lampBulbMaterial.diffuse.contents = NSColor(srgbRed: 1.0, green: 0.94, blue: 0.82, alpha: 1)
        lampBulbMaterial.emission.contents = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.54, alpha: 1)
        lampBulbMaterial.emission.intensity = 1.4
        let bulb = SCNSphere(radius: 0.022)
        bulb.materials = [lampBulbMaterial]
        let bulbNode = SCNNode(geometry: bulb)
        bulbNode.position = SCNVector3(0.142, 0.405, 0.132)
        lampRootNode.addChildNode(bulbNode)

        scene.rootNode.addChildNode(lampRootNode)
    }

    private func buildPlant() {
        plantRootNode.position = SCNVector3(DeskStudio3DLayout.plantBaseX, 0, DeskStudio3DLayout.plantBaseZ)

        let potMat = SCNMaterial()
        potMat.lightingModel = .physicallyBased
        potMat.diffuse.contents = NSColor(srgbRed: 0.82, green: 0.80, blue: 0.76, alpha: 1)
        potMat.roughness.contents = 0.76

        let pot = SCNCone(topRadius: 0.044, bottomRadius: 0.034, height: 0.072)
        pot.radialSegmentCount = 32
        pot.materials = [potMat]
        let potNode = SCNNode(geometry: pot)
        potNode.position = SCNVector3(0, 0.036, 0)
        plantRootNode.addChildNode(potNode)

        let soilMat = SCNMaterial()
        soilMat.lightingModel = .physicallyBased
        soilMat.diffuse.contents = NSColor(srgbRed: 0.16, green: 0.13, blue: 0.10, alpha: 1)
        soilMat.roughness.contents = 0.95
        let soil = SCNCylinder(radius: 0.039, height: 0.008)
        soil.materials = [soilMat]
        let soilNode = SCNNode(geometry: soil)
        soilNode.position = SCNVector3(0, 0.068, 0)
        plantRootNode.addChildNode(soilNode)

        let leafMat = SCNMaterial()
        leafMat.lightingModel = .physicallyBased
        leafMat.diffuse.contents = NSColor(srgbRed: 0.25, green: 0.44, blue: 0.30, alpha: 1)
        leafMat.roughness.contents = 0.54

        // 两圈多肉莲座叶片
        for ring in 0..<2 {
            let count = ring == 0 ? 7 : 5
            let tilt: Float = ring == 0 ? 0.82 : 0.42
            let y: Float = ring == 0 ? 0.086 : 0.098
            let radiusOffset: Float = ring == 0 ? 0.022 : 0.011
            let leafScale: Float = ring == 0 ? 1.0 : 0.74
            for i in 0..<count {
                let angle = Float(i) / Float(count) * Float.pi * 2 + Float(ring) * 0.45
                let leaf = SCNCapsule(capRadius: CGFloat(0.011 * leafScale), height: CGFloat(0.046 * leafScale))
                leaf.materials = [leafMat]
                let leafNode = SCNNode(geometry: leaf)
                leafNode.scale = SCNVector3(1.15, 1.0, 0.48)
                leafNode.position = SCNVector3(cosf(angle) * radiusOffset, y, sinf(angle) * radiusOffset)
                leafNode.eulerAngles = SCNVector3(sinf(angle) * tilt, -angle, -cosf(angle) * tilt)
                plantRootNode.addChildNode(leafNode)
            }
        }

        scene.rootNode.addChildNode(plantRootNode)
    }

    // MARK: - 3D 选中高亮底环

    private func buildSelectionRing() {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = NSColor(srgbRed: 0.56, green: 0.82, blue: 1.0, alpha: 0.85)
        mat.emission.contents = NSColor(srgbRed: 0.50, green: 0.78, blue: 1.0, alpha: 1.0)
        mat.emission.intensity = 0.70
        mat.transparency = 0.45
        selectionRingNode.geometry = SCNTorus(ringRadius: 0.055, pipeRadius: 0.0014)
        selectionRingNode.geometry?.materials = [mat]
        selectionRingNode.isHidden = true
        scene.rootNode.addChildNode(selectionRingNode)
    }

    private func updateSelectionRing(for config: DeskStudio3DSceneSnapshotConfig) {
        switch config.selectedProduct {
        case .figurine where !config.hideFigurine:
            let y = DeskStudio3DLayout.surfaceY(
                x: DeskStudio3DLayout.figurineCenterX,
                z: DeskStudio3DLayout.figurineCenterZ,
                matSpec: config.matSpec,
                hideMat: config.hideMat
            )
            selectionRingNode.isHidden = false
            selectionRingNode.position = SCNVector3(DeskStudio3DLayout.figurineCenterX, y + 0.002, DeskStudio3DLayout.figurineCenterZ)
            selectionRingNode.scale = SCNVector3(1.0, 1.0, 1.0)
        default:
            selectionRingNode.isHidden = true
        }
    }

    // MARK: - 样板间主题与昼夜氛围

    private func applyRoomTheme(_ theme: DeskStudioRoomTheme, ambient: DeskStudioAmbient) {
        currentRoomTheme = theme
        currentAmbient = ambient

        let isNight = ambient == .night
        let deskMaps = DeskStudio3DTextures.deskSurfaceMaps(for: theme)
        if let deskMat = deskTopNode.geometry?.firstMaterial {
            deskMat.diffuse.contents = deskMaps.diffuse
            deskMat.roughness.contents = deskMaps.roughness
            deskMat.normal.contents = deskMaps.normal
        }

        let envMap = DeskStudio3DTextures.environmentMap(for: theme, ambient: ambient)
        scene.lightingEnvironment.contents = envMap

        let wallColor: NSColor
        let floorColor: NSColor
        let windowColor: NSColor
        let bgColor: NSColor

        switch theme {
        case .walnutDusk:
            scene.lightingEnvironment.intensity = isNight ? 0.35 : 0.65
            wallColor = isNight
                ? NSColor(srgbRed: 0.065, green: 0.072, blue: 0.10, alpha: 1)
                : NSColor(srgbRed: 0.165, green: 0.175, blue: 0.22, alpha: 1)
            floorColor = NSColor(srgbRed: 0.09, green: 0.075, blue: 0.065, alpha: 1)
            windowColor = isNight
                ? NSColor(srgbRed: 0.12, green: 0.18, blue: 0.32, alpha: 1)
                : NSColor(srgbRed: 0.38, green: 0.54, blue: 0.80, alpha: 1)
            bgColor = isNight
                ? NSColor(srgbRed: 0.035, green: 0.040, blue: 0.058, alpha: 1)
                : NSColor(srgbRed: 0.085, green: 0.095, blue: 0.130, alpha: 1)
            ambientLight.intensity = isNight ? 36 : 95
            ambientLight.color = NSColor(srgbRed: 0.82, green: 0.86, blue: 0.96, alpha: 1)
            keyFillLight.intensity = isNight ? 130 : 390
            keyFillLight.color = isNight
                ? NSColor(srgbRed: 0.58, green: 0.70, blue: 0.96, alpha: 1)
                : NSColor(srgbRed: 0.98, green: 0.95, blue: 0.91, alpha: 1)
            lampSpotLight.intensity = isNight ? 5.2 : 3.6
            lampSpotLight.color = NSColor(srgbRed: 1.0, green: 0.78, blue: 0.50, alpha: 1)
            lampBulbMaterial.emission.intensity = isNight ? 1.10 : 0.80
            rimLight.intensity = isNight ? 65 : 130
            rimLight.color = NSColor(srgbRed: 0.68, green: 0.80, blue: 1.0, alpha: 1)
            monitorScreenGlowLight.intensity = isNight ? 1.8 : 0.9
            keyboardUnderglowMaterial.emission.intensity = isNight ? 0.65 : 0.25

        case .midnightCyber:
            scene.lightingEnvironment.intensity = isNight ? 0.34 : 0.54
            wallColor = NSColor(srgbRed: 0.050, green: 0.055, blue: 0.082, alpha: 1)
            floorColor = NSColor(srgbRed: 0.040, green: 0.044, blue: 0.060, alpha: 1)
            windowColor = NSColor(srgbRed: 0.28, green: 0.16, blue: 0.52, alpha: 1)
            bgColor = NSColor(srgbRed: 0.028, green: 0.032, blue: 0.050, alpha: 1)
            ambientLight.intensity = isNight ? 36 : 75
            ambientLight.color = NSColor(srgbRed: 0.65, green: 0.74, blue: 1.0, alpha: 1)
            keyFillLight.intensity = isNight ? 150 : 285
            keyFillLight.color = NSColor(srgbRed: 0.74, green: 0.84, blue: 1.0, alpha: 1)
            lampSpotLight.intensity = isNight ? 4.8 : 3.2
            lampSpotLight.color = NSColor(srgbRed: 0.42, green: 0.86, blue: 1.0, alpha: 1)
            lampBulbMaterial.emission.intensity = isNight ? 1.00 : 0.75
            rimLight.intensity = isNight ? 115 : 130
            rimLight.color = NSColor(srgbRed: 0.84, green: 0.45, blue: 1.0, alpha: 1)
            monitorScreenGlowLight.intensity = isNight ? 2.2 : 1.2
            keyboardUnderglowMaterial.emission.intensity = isNight ? 0.90 : 0.55

        case .minimalistDaylight:
            scene.lightingEnvironment.intensity = isNight ? 0.46 : 0.76
            wallColor = isNight
                ? NSColor(srgbRed: 0.16, green: 0.17, blue: 0.19, alpha: 1)
                : NSColor(srgbRed: 0.78, green: 0.77, blue: 0.75, alpha: 1)
            floorColor = isNight
                ? NSColor(srgbRed: 0.14, green: 0.13, blue: 0.12, alpha: 1)
                : NSColor(srgbRed: 0.62, green: 0.58, blue: 0.53, alpha: 1)
            windowColor = isNight
                ? NSColor(srgbRed: 0.28, green: 0.34, blue: 0.46, alpha: 1)
                : NSColor(srgbRed: 0.94, green: 0.96, blue: 0.98, alpha: 1)
            bgColor = isNight
                ? NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1)
                : NSColor(srgbRed: 0.64, green: 0.66, blue: 0.70, alpha: 1)
            ambientLight.intensity = isNight ? 65 : 155
            ambientLight.color = NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1)
            keyFillLight.intensity = isNight ? 180 : 430
            keyFillLight.color = NSColor(srgbRed: 1.0, green: 0.985, blue: 0.96, alpha: 1)
            lampSpotLight.intensity = isNight ? 4.2 : 1.8
            lampSpotLight.color = NSColor(srgbRed: 1.0, green: 0.88, blue: 0.72, alpha: 1)
            lampBulbMaterial.emission.intensity = isNight ? 0.85 : 0.40
            rimLight.intensity = isNight ? 80 : 125
            rimLight.color = NSColor(srgbRed: 0.95, green: 0.97, blue: 1.0, alpha: 1)
            monitorScreenGlowLight.intensity = isNight ? 1.2 : 0.4
            keyboardUnderglowMaterial.emission.intensity = isNight ? 0.40 : 0.14
        }

        scene.background.contents = bgColor
        roomBackWallNode.geometry?.firstMaterial?.diffuse.contents = wallColor
        roomFloorNode.geometry?.firstMaterial?.diffuse.contents = floorColor
        windowGlowNode.geometry?.firstMaterial?.diffuse.contents = windowColor
        windowGlowNode.geometry?.firstMaterial?.emission.contents = windowColor
        windowGlowNode.geometry?.firstMaterial?.emission.intensity = isNight ? 0.20 : 0.45
    }

    // MARK: - 自定义精密几何体生成

    /// 生成真实物理尺寸圆角倒角 4mm 桌垫几何体：
    /// Element 0 = 顶面平面（精确 0…1 平面 UV，零变形贴合 `flatMatTexture`）；
    /// Element 1 = 2mm 倒角环 + 4mm 锁边侧壁 + 底面。
    public nonisolated static func makeDeskMatGeometry(
        width: Float,
        depth: Float,
        thickness: Float,
        cornerRadius: Float
    ) -> SCNGeometry {
        let hw = width * 0.5
        let hd = depth * 0.5
        let r = min(cornerRadius, min(hw, hd) * 0.45)
        let bevel = min(thickness * 0.36, 0.0014)
        let arcSegs = 6

        // 顺时针（俯视）采样圆角外轮廓点
        func roundedOutline(inset: Float) -> [(Float, Float)] {
            let ir = max(0.001, r - inset)
            let iw = max(0.002, hw - inset)
            let id = max(0.002, hd - inset)
            let corners: [(cx: Float, cz: Float, startAngle: Float)] = [
                (iw - ir, -id + ir, -Float.pi / 2), // 右后
                (iw - ir,  id - ir,  0),            // 右前
                (-iw + ir, id - ir,  Float.pi / 2), // 左前
                (-iw + ir, -id + ir, Float.pi),     // 左后
            ]
            var pts: [(Float, Float)] = []
            pts.reserveCapacity(4 * (arcSegs + 1))
            for c in corners {
                for s in 0...arcSegs {
                    let a = c.startAngle + Float(s) / Float(arcSegs) * (Float.pi / 2)
                    pts.append((c.cx + cosf(a) * ir, c.cz + sinf(a) * ir))
                }
            }
            return pts
        }

        let topRing = roundedOutline(inset: bevel)
        let outerRing = roundedOutline(inset: 0)
        let n = topRing.count

        var positions: [SCNVector3] = []
        var normals: [SCNVector3] = []
        var uvs: [CGPoint] = []
        var topIndices: [UInt32] = []
        var edgeIndices: [UInt32] = []

        // 顶面中心点（UV: u=0.5, v=0.5；顶面法线 +Y）
        let centerIdx = UInt32(positions.count)
        positions.append(SCNVector3(0, thickness, 0))
        normals.append(SCNVector3(0, 1, 0))
        uvs.append(CGPoint(x: 0.5, y: 0.5))

        let topStart = UInt32(positions.count)
        for p in topRing {
            positions.append(SCNVector3(p.0, thickness, p.1))
            normals.append(SCNVector3(0, 1, 0))
            let u = CGFloat((p.0 + hw) / width)
            // SceneKit Metal 纹理坐标：v = 0 为 CGImage 顶边（对应桌垫后沿 -Z），v = 1 为底边（对应前沿 +Z）
            let v = CGFloat((p.1 + hd) / depth)
            uvs.append(CGPoint(x: u, y: v))
        }
        // CCW 正面朝 +Y（从上往下看为逆时针，而 topRing 是顺时针，所以取 center -> next -> cur）
        for i in 0..<n {
            let cur = topStart + UInt32(i)
            let next = topStart + UInt32((i + 1) % n)
            topIndices.append(contentsOf: [centerIdx, next, cur])
        }

        // 倒角斜面 + 垂直侧壁（Element 1）
        var perimeterDist: [Float] = [0]
        for i in 1...n {
            let a = outerRing[i - 1]
            let b = outerRing[i % n]
            perimeterDist.append(perimeterDist.last! + hypotf(b.0 - a.0, b.1 - a.1))
        }
        let totalPerim = max(0.001, perimeterDist.last!)

        func appendStrip(
            upper: [(Float, Float)],
            upperY: Float,
            lower: [(Float, Float)],
            lowerY: Float,
            vUpper: CGFloat,
            vLower: CGFloat,
            upBias: Float
        ) {
            let base = UInt32(positions.count)
            for i in 0...n {
                let idx = i % n
                let up = upper[idx]
                let lo = lower[idx]
                let nextLo = lower[(idx + 1) % n]
                let prevLo = lower[(idx - 1 + n) % n]
                // 切线方向（顺时针），外法线在 XZ 平面为 (dz, -dx)
                let tx = nextLo.0 - prevLo.0
                let tz = nextLo.1 - prevLo.1
                var nx = tz
                var nz = -tx
                let ny = upBias
                let len = max(1e-5, sqrtf(nx * nx + ny * ny + nz * nz))
                nx /= len; nz /= len
                let norm = SCNVector3(nx, ny / len, nz)
                let u = CGFloat(perimeterDist[i] / totalPerim)

                positions.append(SCNVector3(up.0, upperY, up.1))
                normals.append(norm)
                uvs.append(CGPoint(x: u, y: vUpper))

                positions.append(SCNVector3(lo.0, lowerY, lo.1))
                normals.append(norm)
                uvs.append(CGPoint(x: u, y: vLower))
            }
            for i in 0..<n {
                let u0 = base + UInt32(i * 2)
                let l0 = u0 + 1
                let u1 = u0 + 2
                let l1 = u0 + 3
                edgeIndices.append(contentsOf: [u0, u1, l0, l0, u1, l1])
            }
        }

        // 上倒角环（顶面边 → 外沿肩部）
        appendStrip(upper: topRing, upperY: thickness, lower: outerRing, lowerY: thickness - bevel, vUpper: 0.0, vLower: 0.35, upBias: 0.75)
        // 垂直锁边侧壁
        appendStrip(upper: outerRing, upperY: thickness - bevel, lower: outerRing, lowerY: 0, vUpper: 0.35, vLower: 1.0, upBias: 0.0)

        let posSource = SCNGeometrySource(vertices: positions)
        let normSource = SCNGeometrySource(normals: normals)
        let uvSource = SCNGeometrySource(textureCoordinates: uvs)

        let topEl = SCNGeometryElement(indices: topIndices, primitiveType: .triangles)
        let edgeEl = SCNGeometryElement(indices: edgeIndices, primitiveType: .triangles)
        return SCNGeometry(sources: [posSource, normSource, uvSource], elements: [topEl, edgeEl])
    }

    /// 生成真实 65%（67 键）立体梯形机械键帽网格（单次批处理，含凹面顶与 4 侧坡面）。
    /// - Element 0：热升华印图键帽（`.fullSet` 为全部 67 键连续 UV，`.spacebar` 仅 6.25u 空格键）
    /// - Element 1：标准米白字母区键帽（`.spacebar` 模式用）
    /// - Element 2：标准深蓝大键帽（`.spacebar` 模式用）
    public nonisolated static func make67KeycapGeometry(style: DeskStudioKeycapStyle) -> SCNGeometry {
        struct KeyDef {
            let colU: Float
            let widthU: Float
            let row: Int
            let isModifier: Bool
            let isSpacebar: Bool
        }

        // 标准 65% 67 键布局（每行总宽 16u）
        let rowSpecs: [[(Float, Bool, Bool)]] = [
            // Row 0: Esc, 1..=, Backspace(2u), Del
            [(1, true, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (1, false, false), (2, true, false), (1, true, false)],
            // Row 1: Tab(1.5), Q..], \(1.5), PgUp
            [(1.5, true, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (1, false, false), (1.5, true, false), (1, true, false)],
            // Row 2: Caps(1.75), A..', Enter(2.25), PgDn
            [(1.75, true, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (2.25, true, false), (1, true, false)],
            // Row 3: LShift(2.25), Z../, RShift(1.75), Up, End
            [(2.25, true, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1, false, false), (1, false, false), (1, false, false), (1, false, false),
             (1, false, false), (1.75, true, false), (1, true, false), (1, true, false)],
            // Row 4: Ctrl/Win/Alt(1.25×3), Space(6.25), Alt/Fn(1×2), Left/Down/Right(1×3) — 补 0.25u 间隙对齐 16u
            [(1.25, true, false), (1.25, true, false), (1.25, true, false), (6.25, false, true),
             (1.0, true, false), (1.0, true, false), (1.0, true, false), (1.0, true, false), (1.0, true, false), (1.0, true, false)],
        ]

        var keys: [KeyDef] = []
        for (rowIdx, row) in rowSpecs.enumerated() {
            var cursor: Float = 0
            for (w, isMod, isSpace) in row {
                keys.append(KeyDef(colU: cursor, widthU: w, row: rowIdx, isModifier: isMod, isSpacebar: isSpace))
                cursor += w
            }
        }

        let pitch: Float = 0.01905 // 真实机械键盘 19.05mm 标准键距
        let totalU: Float = 16.0
        let totalRows: Float = 5.0
        let spanW = totalU * pitch
        let spanD = totalRows * pitch
        let gap: Float = 0.0014
        let topInset: Float = 0.0024
        // Cherry 原厂分排高度（R1 最高，R3 最低，R4 略抬）
        let rowHeights: [Float] = [0.0094, 0.0086, 0.0079, 0.0083, 0.0088]

        var positions: [SCNVector3] = []
        var normals: [SCNVector3] = []
        var uvs: [CGPoint] = []
        var printIndices: [UInt32] = []
        var alphaIndices: [UInt32] = []
        var modIndices: [UInt32] = []

        func addQuad(
            _ a: SCNVector3, _ b: SCNVector3, _ c: SCNVector3, _ d: SCNVector3,
            uvA: CGPoint, uvB: CGPoint, uvC: CGPoint, uvD: CGPoint,
            bucket: inout [UInt32]
        ) {
            let ux: CGFloat = b.x - a.x, uy: CGFloat = b.y - a.y, uz: CGFloat = b.z - a.z
            let vx: CGFloat = c.x - a.x, vy: CGFloat = c.y - a.y, vz: CGFloat = c.z - a.z
            var nx: CGFloat = uy * vz - uz * vy
            var ny: CGFloat = uz * vx - ux * vz
            var nz: CGFloat = ux * vy - uy * vx
            let len: CGFloat = max(1e-6, (nx * nx + ny * ny + nz * nz).squareRoot())
            nx /= len; ny /= len; nz /= len
            let n = SCNVector3(nx, ny, nz)

            let base = UInt32(positions.count)
            positions.append(contentsOf: [a, b, c, d])
            normals.append(contentsOf: [n, n, n, n])
            uvs.append(contentsOf: [uvA, uvB, uvC, uvD])
            bucket.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }

        for key in keys {
            let x0 = -spanW * 0.5 + key.colU * pitch + gap * 0.5
            let x1 = -spanW * 0.5 + (key.colU + key.widthU) * pitch - gap * 0.5
            let z0 = -spanD * 0.5 + Float(key.row) * pitch + gap * 0.5
            let z1 = -spanD * 0.5 + Float(key.row + 1) * pitch - gap * 0.5
            let h = rowHeights[min(key.row, rowHeights.count - 1)]

            let tx0 = x0 + topInset
            let tx1 = x1 - topInset
            let tz0 = z0 + topInset
            let tz1 = z1 - topInset

            func uvFor(_ x: Float, _ z: Float) -> CGPoint {
                if style == .spacebar && key.isSpacebar {
                    return CGPoint(
                        x: CGFloat((x - x0) / max(0.001, x1 - x0)),
                        y: CGFloat((z - z0) / max(0.001, z1 - z0))
                    )
                }
                return CGPoint(
                    x: CGFloat((x + spanW * 0.5) / spanW),
                    y: CGFloat((z + spanD * 0.5) / spanD)
                )
            }

            let bTL = SCNVector3(x0, 0, z0)
            let bTR = SCNVector3(x1, 0, z0)
            let bBR = SCNVector3(x1, 0, z1)
            let bBL = SCNVector3(x0, 0, z1)

            let tTL = SCNVector3(tx0, h, tz0)
            let tTR = SCNVector3(tx1, h, tz0)
            let tBR = SCNVector3(tx1, h, tz1)
            let tBL = SCNVector3(tx0, h, tz1)

            let usePrint = (style == .fullSet) || key.isSpacebar
            func emitInto(_ bucket: inout [UInt32]) {
                // 顶面（CCW 朝 +Y）
                addQuad(tTL, tBL, tBR, tTR, uvA: uvFor(tx0, tz0), uvB: uvFor(tx0, tz1), uvC: uvFor(tx1, tz1), uvD: uvFor(tx1, tz0), bucket: &bucket)
                // 前坡面（+Z，面向用户）
                addQuad(tBL, bBL, bBR, tBR, uvA: uvFor(tx0, tz1), uvB: uvFor(x0, z1), uvC: uvFor(x1, z1), uvD: uvFor(tx1, tz1), bucket: &bucket)
                // 后坡面（-Z）
                addQuad(tTR, bTR, bTL, tTL, uvA: uvFor(tx1, tz0), uvB: uvFor(x1, z0), uvC: uvFor(x0, z0), uvD: uvFor(tx0, tz0), bucket: &bucket)
                // 左坡面（-X）
                addQuad(tTL, bTL, bBL, tBL, uvA: uvFor(tx0, tz0), uvB: uvFor(x0, z0), uvC: uvFor(x0, z1), uvD: uvFor(tx0, tz1), bucket: &bucket)
                // 右坡面（+X）
                addQuad(tBR, bBR, bTR, tTR, uvA: uvFor(tx1, tz1), uvB: uvFor(x1, z1), uvC: uvFor(x1, z0), uvD: uvFor(tx1, tz0), bucket: &bucket)
            }

            if usePrint {
                emitInto(&printIndices)
            } else if key.isModifier {
                emitInto(&modIndices)
            } else {
                emitInto(&alphaIndices)
            }
        }

        let posSource = SCNGeometrySource(vertices: positions)
        let normSource = SCNGeometrySource(normals: normals)
        let uvSource = SCNGeometrySource(textureCoordinates: uvs)

        // 保证三个元素槽始终有效（空元素给一个退化三角形避免 SceneKit 忽略空 element 导致材质错位）
        func safeElement(_ indices: [UInt32]) -> SCNGeometryElement {
            let payload = indices.isEmpty ? [UInt32(0), UInt32(0), UInt32(0)] : indices
            return SCNGeometryElement(indices: payload, primitiveType: .triangles)
        }

        return SCNGeometry(
            sources: [posSource, normSource, uvSource],
            elements: [safeElement(printIndices), safeElement(alphaIndices), safeElement(modIndices)]
        )
    }

    /// 生成流畅的人体工学无线鼠标立体外壳（非原始球体，带真实掌托隆起与前端收窄曲线）。
    private nonisolated static func makeErgonomicMouseGeometry() -> SCNGeometry {
        let len: Float = 0.116
        let maxHalfW: Float = 0.032
        let maxH: Float = 0.037
        let zSlices = 18
        let aSlices = 16

        var positions: [SCNVector3] = []
        var normals: [SCNVector3] = []
        var indices: [UInt32] = []

        for iz in 0...zSlices {
            let t = Float(iz) / Float(zSlices) // 0=前端(-Z), 1=后端(+Z)
            let z = (t - 0.5) * len

            // 轮廓宽（前端略窄、中部收腰、掌部饱满、尾部圆收）
            let sinT = sinf(t * Float.pi)
            let waist = 1.0 - 0.08 * expf(-powf((t - 0.42) / 0.16, 2))
            let halfW = max(0.001, maxHalfW * powf(max(0, sinT), 0.56) * waist * (0.90 + 0.14 * t))

            // 轮廓高（掌托最高点在 t ≈ 0.56，前端低伏方便点击）
            let hump = powf(max(0, sinf(powf(t, 0.85) * Float.pi)), 0.72)
            let height = max(0.001, maxH * hump)

            for ia in 0...aSlices {
                let u = Float(ia) / Float(aSlices)
                let theta = u * Float.pi // 0=右侧底部, pi/2=顶部脊线, pi=左侧底部
                let x = cosf(theta) * halfW
                let y = max(0.001, powf(sinf(theta), 0.78) * height)
                positions.append(SCNVector3(x, y, z))

                let nx = cosf(theta) / max(0.005, halfW)
                let ny = max(0.15, sinf(theta)) / max(0.005, height)
                let nz = (t - 0.52) * 18.0
                let nlen = max(1e-5, sqrtf(nx * nx + ny * ny + nz * nz))
                normals.append(SCNVector3(nx / nlen, ny / nlen, nz / nlen))
            }
        }

        let stride = aSlices + 1
        for iz in 0..<zSlices {
            for ia in 0..<aSlices {
                let a = UInt32(iz * stride + ia)
                let b = a + 1
                let c = a + UInt32(stride)
                let d = c + 1
                // CCW 外法线朝上/朝外，确保鼠标实体外壳完整着色不被背面剔除
                indices.append(contentsOf: [a, b, c, b, d, c])
            }
        }

        let posSource = SCNGeometrySource(vertices: positions)
        let normSource = SCNGeometrySource(normals: normals)
        let el = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        return SCNGeometry(sources: [posSource, normSource], elements: [el])
    }
}
