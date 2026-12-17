import SwiftUI
import AppKit
import SceneKit

// MARK: - 3D 桌搭实时交互视口（VR 看房式轨道环视 + 缩放 + 平移 + 3D 拾取）

struct DeskStudio3DViewport: NSViewRepresentable {
    let controller: DeskStudio3DSceneController
    let onSelectProduct: (DeskStudioProduct) -> Void
    let onResetCamera: () -> Void

    func makeNSView(context: Context) -> DeskStudioInteractiveSCNView {
        let view = DeskStudioInteractiveSCNView(frame: .zero, options: [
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
        view.sceneController = controller
        view.onSelectProduct = onSelectProduct
        view.onResetCamera = onResetCamera
        return view
    }

    func updateNSView(_ nsView: DeskStudioInteractiveSCNView, context: Context) {
        if nsView.scene !== controller.scene {
            nsView.scene = controller.scene
        }
        if nsView.pointOfView !== controller.cameraNode {
            nsView.pointOfView = controller.cameraNode
        }
        nsView.sceneController = controller
        nsView.onSelectProduct = onSelectProduct
        nsView.onResetCamera = onResetCamera
    }
}

/// 自定义 SceneKit 视口：
/// - 左键拖拽：平滑 360° 轨道环视（锁定俯仰范围，永不穿到桌底）
/// - 右键 / Option+左键拖拽：桌面平移
/// - 滚轮 / 触控板双指捏合：无级缩放（可贴脸看键帽侧面与桌垫锁边）
/// - 单击 3D 物体：射线拾取并选中对应定制产品
/// - 双击：丝滑复位至当前预设机位
final class DeskStudioInteractiveSCNView: SCNView {
    weak var sceneController: DeskStudio3DSceneController?
    var onSelectProduct: ((DeskStudioProduct) -> Void)?
    var onResetCamera: (() -> Void)?

    private var lastDragPoint: NSPoint = .zero
    private var mouseDownPoint: NSPoint = .zero
    private var didDragSinceMouseDown = false
    private var isPanning = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseDownPoint = pt
        lastDragPoint = pt
        didDragSinceMouseDown = false
        isPanning = event.modifierFlags.contains(.option)

        if event.clickCount == 2 {
            onResetCamera?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let dx = Float(pt.x - lastDragPoint.x)
        let dy = Float(pt.y - lastDragPoint.y)
        lastDragPoint = pt

        if hypot(pt.x - mouseDownPoint.x, pt.y - mouseDownPoint.y) > 3.5 {
            didDragSinceMouseDown = true
        }

        if isPanning {
            sceneController?.panBy(deltaRight: dx, deltaUp: -dy)
        } else {
            sceneController?.orbitBy(deltaYaw: -dx * 0.0068, deltaPitch: -dy * 0.0056)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !didDragSinceMouseDown, event.clickCount == 1 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let hits = hitTest(pt, options: [
            .searchMode: SCNHitTestSearchMode.closest.rawValue,
            .ignoreHiddenNodes: true
        ])
        if let first = hits.first, let product = DeskStudio3DSceneController.product(for: first.node) {
            onSelectProduct?(product)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        lastDragPoint = convert(event.locationInWindow, from: nil)
    }

    override func rightMouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let dx = Float(pt.x - lastDragPoint.x)
        let dy = Float(pt.y - lastDragPoint.y)
        lastDragPoint = pt
        sceneController?.panBy(deltaRight: dx, deltaUp: -dy)
    }

    override func scrollWheel(with event: NSEvent) {
        let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.0042 : event.scrollingDeltaY * 0.032
        let factor = Float(exp(-max(-0.35, min(0.35, rawDelta))))
        sceneController?.zoomBy(factor: factor)
    }

    override func magnify(with event: NSEvent) {
        let clamped = max(-0.4, min(0.4, event.magnification))
        let factor = Float(1.0 / (1.0 + clamped))
        sceneController?.zoomBy(factor: factor)
    }
}
