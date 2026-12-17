import SwiftUI
import AppKit
import SceneKit
import Metal
import simd

// MARK: - 2.5D 照片级深度视差实时交互舞台（SceneKit Metal 驱动）
//
// 把写真实拍图（内置实景或路线 1 实拍铺垫成图）映射到平滑连续的 2.5D 深度位移网格：
// - 100% 保留实拍照片级光影与材质质感，彻底告别代码拼方块的塑料感；
// - 左键拖拽平滑微环视（左右 ±13°、俯仰 ±8°，自动限位零黑边、零边缘拉丝）；
// - 滚轮 / 双指捏合无级缩放（1.0× ~ 2.8×），右键/Option+拖拽自由平移，双击丝滑复位；
// - 顶部「全景 / 俯视 / 特写」丝滑平滑运镜，静止时不连续渲染、零 GPU 空转。

@MainActor
final class DeskStudioParallaxSceneController: NSObject {
    let scene = SCNScene()
    let cameraNode = SCNNode()

    private let meshNode = SCNNode()
    private let material = SCNMaterial()
    private var currentAspect: Float = 1672.0 / 941.0
    private var currentDepthKey: String = "builtin"

    // 相机视差参数（弧度 / 缩放 / 焦点）
    private var yaw: Float = 0           // [-0.22, +0.22] rad (~±12.6°)
    private var pitch: Float = 0         // [-0.14, +0.14] rad (~±8°)
    private var zoom: Float = 1.0        // [1.0, 2.8]
    private var focusU: Float = 0.5      // [0.15, 0.85]
    private var focusV: Float = 0.5      // [0.15, 0.85]

    private let baseFOV: Float = 48.0
    private let safeMarginFOV: Float = 38.5 // 收窄视场角留足 2.5D 视差安全边距，彻底杜绝边缘露黑边

    var onUserInteracted: ((Bool) -> Void)?

    override init() {
        super.init()
        scene.background.contents = NSColor(srgbRed: 0.065, green: 0.068, blue: 0.086, alpha: 1)

        material.lightingModel = .constant
        material.isDoubleSided = true
        material.diffuse.magnificationFilter = .linear
        material.diffuse.minificationFilter = .linear
        material.diffuse.mipFilter = .linear
        material.diffuse.wrapS = .clamp
        material.diffuse.wrapT = .clamp

        scene.rootNode.addChildNode(meshNode)

        let cam = SCNCamera()
        cam.fieldOfView = CGFloat(safeMarginFOV)
        cam.zNear = 0.05
        cam.zFar = 20.0
        cameraNode.camera = cam
        scene.rootNode.addChildNode(cameraNode)

        rebuildMesh(depthGrid: DeskStudioPhotoTryOnEngine.makeBuiltinDepthGrid(), aspect: currentAspect)
        applyCameraPose(animated: false)
    }

    func updateContent(image: CGImage, depthGrid: DeskStudioDepthGrid?, depthKey: String = "builtin") {
        let aspect = Float(image.width) / Float(max(1, image.height))
        let needRebuild = abs(aspect - currentAspect) > 0.015 || meshNode.geometry == nil || depthKey != currentDepthKey
        currentAspect = aspect
        material.diffuse.contents = image
        if needRebuild {
            currentDepthKey = depthKey
            rebuildMesh(depthGrid: depthGrid ?? DeskStudioPhotoTryOnEngine.makeBuiltinDepthGrid(), aspect: aspect)
        }
    }

    func setPreset(mode: DeskStudioViewingMode, product: DeskStudioProduct, matSpec: DeskStudioMatSpec, animated: Bool) {
        let cam2D = DeskStudioCamera.camera(for: mode, product: product, matSpec: matSpec)
        switch mode {
        case .panorama:
            yaw = 0
            pitch = 0
            zoom = 1.0
            focusU = 0.5
            focusV = 0.5
        case .overhead:
            yaw = 0
            pitch = -0.11 // 轻微向下俯视，突出桌面层次
            zoom = 1.48
            focusU = 0.5
            focusV = 0.74
        case .closeup:
            zoom = min(2.45, Float(cam2D.zoom) * 0.92)
            focusU = Float(cam2D.focusX)
            focusV = Float(cam2D.focusY)
            switch product {
            case .keycap:
                yaw = 0.03
                pitch = -0.07
            case .mat:
                yaw = matSpec.isMousePadOnly ? -0.07 : 0
                pitch = -0.09
            case .figurine:
                yaw = 0.08
                pitch = -0.02
            case .monitor:
                yaw = 0
                pitch = 0.02
            }
        }
        applyCameraPose(animated: animated)
        onUserInteracted?(false)
    }

    func orbitBy(deltaYaw: Float, deltaPitch: Float) {
        // 放大时适当放宽视角范围，全景时严格限位防露黑边
        let maxYaw: Float = 0.165 + min(0.08, (zoom - 1.0) * 0.05)
        let maxPitch: Float = 0.105 + min(0.05, (zoom - 1.0) * 0.03)
        yaw = min(maxYaw, max(-maxYaw, yaw + deltaYaw))
        pitch = min(maxPitch, max(-maxPitch, pitch + deltaPitch))
        applyCameraPose(animated: false)
        onUserInteracted?(true)
    }

    func zoomBy(factor: Float) {
        zoom = min(2.8, max(1.0, zoom * factor))
        if zoom <= 1.02 {
            // 缩回 1× 时焦点温柔回中，不偏出画框
            focusU = focusU * 0.85 + 0.5 * 0.15
            focusV = focusV * 0.85 + 0.5 * 0.15
        }
        clampFocus()
        applyCameraPose(animated: false)
        onUserInteracted?(true)
    }

    func panBy(deltaU: Float, deltaV: Float) {
        guard zoom > 1.03 else { return }
        focusU += deltaU / zoom
        focusV += deltaV / zoom
        clampFocus()
        applyCameraPose(animated: false)
        onUserInteracted?(true)
    }

    private func clampFocus() {
        let maxOffset = max(0, (zoom - 1.0) / (2.0 * zoom) * 0.88)
        focusU = min(0.5 + maxOffset, max(0.5 - maxOffset, focusU))
        focusV = min(0.5 + maxOffset, max(0.5 - maxOffset, focusV))
    }

    private func applyCameraPose(animated: Bool) {
        let targetZ: Float = -1.42
        let targetX = (focusU - 0.5) * 2.0 * tanf(baseFOV * .pi / 360.0) * currentAspect * (-targetZ) * 0.65
        let targetY = (0.5 - focusV) * 2.0 * tanf(baseFOV * .pi / 360.0) * (-targetZ) * 0.65
        let pivot = SIMD3<Float>(targetX, targetY, targetZ)
        let radius: Float = 1.42

        // 绕焦点做真实 3D 视差微轨道偏移
        let camX = pivot.x + sinf(yaw) * cosf(pitch) * radius
        let camY = pivot.y - sinf(pitch) * radius
        let camZ = pivot.z + cosf(yaw) * cosf(pitch) * radius

        let targetFOV = CGFloat(safeMarginFOV / max(1.0, zoom))

        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.45 : 0.0
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        cameraNode.position = SCNVector3(camX, camY, camZ)
        cameraNode.look(at: SCNVector3(pivot.x, pivot.y, pivot.z))
        cameraNode.camera?.fieldOfView = targetFOV
        SCNTransaction.commit()
    }

    private func rebuildMesh(depthGrid: DeskStudioDepthGrid, aspect: Float) {
        let cols = 160
        let rows = 96
        let tanHalfY = tanf(baseFOV * .pi / 360.0)
        let tanHalfX = tanHalfY * aspect

        var positions: [SCNVector3] = []
        var uvs: [CGPoint] = []
        var indices: [UInt32] = []
        positions.reserveCapacity((cols + 1) * (rows + 1))
        uvs.reserveCapacity((cols + 1) * (rows + 1))

        for iy in 0...rows {
            let v = Float(iy) / Float(rows)
            let ndcY = 1.0 - 2.0 * v
            for ix in 0...cols {
                let u = Float(ix) / Float(cols)
                let ndcX = 2.0 * u - 1.0
                let invD = depthGrid.sample(u: u, v: v)
                // 克制而有层次的虚拟景深范围（1.12m ~ 1.96m），既有明显 3D 空间感又绝不拉扯键鼠边缘
                let zDist: Float = 1.0 / (0.51 + invD * 0.38)
                let x = ndcX * tanHalfX * zDist
                let y = ndcY * tanHalfY * zDist
                positions.append(SCNVector3(x, y, -zDist))
                uvs.append(CGPoint(x: CGFloat(u), y: CGFloat(v)))
            }
        }

        let strideCols = cols + 1
        for iy in 0..<rows {
            for ix in 0..<cols {
                let a = UInt32(iy * strideCols + ix)
                let b = a + 1
                let c = a + UInt32(strideCols)
                let d = c + 1
                indices.append(contentsOf: [a, c, b, b, c, d])
            }
        }

        let geo = SCNGeometry(
            sources: [SCNGeometrySource(vertices: positions), SCNGeometrySource(textureCoordinates: uvs)],
            elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)]
        )
        geo.materials = [material]
        meshNode.geometry = geo
    }

    /// 离屏渲染当前 2.5D 视角的 1920×1080 高清截图（用于导出场景预览）。
    func renderSnapshot(width: Int = 1920, height: Int = 1080) -> CGImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        renderer.autoenablesDefaultLighting = false
        let img = renderer.snapshot(atTime: 0, with: CGSize(width: width, height: height), antialiasingMode: .multisampling4X)
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}

struct DeskStudioParallaxViewport: NSViewRepresentable {
    let controller: DeskStudioParallaxSceneController
    let onResetCamera: () -> Void

    func makeNSView(context: Context) -> DeskStudioParallaxSCNView {
        let view = DeskStudioParallaxSCNView(frame: .zero, options: [
            SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue
        ])
        view.scene = controller.scene
        view.pointOfView = controller.cameraNode
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.rendersContinuously = false
        view.isJitteringEnabled = false
        view.backgroundColor = NSColor(srgbRed: 0.065, green: 0.068, blue: 0.086, alpha: 1)
        view.parallaxController = controller
        view.onResetCamera = onResetCamera
        return view
    }

    func updateNSView(_ nsView: DeskStudioParallaxSCNView, context: Context) {
        if nsView.scene !== controller.scene {
            nsView.scene = controller.scene
        }
        if nsView.pointOfView !== controller.cameraNode {
            nsView.pointOfView = controller.cameraNode
        }
        nsView.parallaxController = controller
        nsView.onResetCamera = onResetCamera
    }
}

final class DeskStudioParallaxSCNView: SCNView {
    weak var parallaxController: DeskStudioParallaxSceneController?
    var onResetCamera: (() -> Void)?

    private var lastPoint: NSPoint = .zero
    private var isPanning = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        lastPoint = convert(event.locationInWindow, from: nil)
        isPanning = event.modifierFlags.contains(.option)
        if event.clickCount == 2 {
            onResetCamera?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let dx = Float(pt.x - lastPoint.x)
        let dy = Float(pt.y - lastPoint.y)
        lastPoint = pt

        if isPanning {
            let w = max(Float(bounds.width), 1)
            let h = max(Float(bounds.height), 1)
            parallaxController?.panBy(deltaU: -dx / w, deltaV: dy / h)
        } else {
            parallaxController?.orbitBy(deltaYaw: -dx * 0.0014, deltaPitch: -dy * 0.0011)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        lastPoint = convert(event.locationInWindow, from: nil)
    }

    override func rightMouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let dx = Float(pt.x - lastPoint.x)
        let dy = Float(pt.y - lastPoint.y)
        lastPoint = pt
        let w = max(Float(bounds.width), 1)
        let h = max(Float(bounds.height), 1)
        parallaxController?.panBy(deltaU: -dx / w, deltaV: dy / h)
    }

    override func scrollWheel(with event: NSEvent) {
        let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.0038 : event.scrollingDeltaY * 0.028
        let factor = Float(exp(-max(-0.30, min(0.30, rawDelta))))
        parallaxController?.zoomBy(factor: factor)
    }

    override func magnify(with event: NSEvent) {
        let clamped = max(-0.35, min(0.35, event.magnification))
        let factor = Float(1.0 + clamped)
        parallaxController?.zoomBy(factor: factor)
    }
}
