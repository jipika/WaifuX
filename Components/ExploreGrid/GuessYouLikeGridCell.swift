import AppKit
import SwiftUI

/// 猜你喜欢网格 Cell（NSCollectionView 版）
///
/// 性能关键设计：
/// - 封面图：基类 Kingfisher 管线（降采样 + 候选 URL 回退 + 取消在飞下载 + 复用清理），
///   首次上屏用纯 CoreAnimation opacity 淡入。
/// - 增量重配：当 `dealt` 从 `false → true` 触发发牌时，如果 `item` 内容未变化，
///   完全跳过 `overlayHost.rootView` 重建和 `loadImage`，发牌首帧零 SwiftUI diff。
/// - 布局缓存：缓存 `lastOverlayBounds` / `lastShadowBounds`，阻止基类 `viewDidLayout`
///   在 hover 期间每帧重设 `NSHostingView.frame` 与重建 `CGPath`。
/// - 倾斜节流：仅在 `isHovered && isHoverInteractionEnabled` 且指针位移 ≥ 2pt 时更新 3D 变换。
///
/// 变换分层（互不干扰）：
/// - root view.layer：倾斜 + 发牌变换 + 投影（本类独占）
/// - cardSurfaceView.layer：hover 1.02 缩放（基类独占）
final class GuessYouLikeGridCell: ExploreGridItem {

    /// 固定卡片尺寸（260 × 360）
    static let cardSize = CGSize(width: 260, height: 360)

    private enum Layout {
        static let cornerRadius: CGFloat = 28
        static let maxTiltAngle: CGFloat = 6
        static let perspectiveDistance: CGFloat = 600
        static let hoverAnimationDuration: CFTimeInterval = 0.15
        static let imageFadeDuration: CFTimeInterval = 0.18
        static let tiltMoveThreshold: CGFloat = 2.0
        /// 干脆利落的发牌弹簧参数
        static let dealSpringResponse: Double = 0.42
        static let dealSpringDampingFraction: Double = 0.78
        static let dealDelayPerIndex: Double = 0.045
        static let dealHiddenOffset: CGFloat = 280
        static let dealHiddenOffsetPerIndex: CGFloat = 6
    }

    private static let tiltAnimationKey = "gyl-card-tilt"
    private static let dealTransformAnimationKey = "gyl-card-deal-transform"
    private static let dealOpacityAnimationKey = "gyl-card-deal-opacity"
    private static let coverFadeAnimationKey = "gyl-cover-fade"

    // MARK: - 状态

    private var onDetail: ((GuessYouLikeItem) -> Void)?
    private var onDownload: ((GuessYouLikeItem) -> Void)?
    /// 当前已渲染到 `overlayHost` 的数据快照；相同则跳过 SwiftUI 重建
    private var configuredItem: GuessYouLikeItem?
    /// 上一次 configure 时的发牌状态：false→true 翻转才播放发牌动画
    private var lastDealt: Bool?
    private var imageFadeObservation: NSKeyValueObservation?
    private var lastOverlayBounds: CGRect = .zero
    private var lastShadowBounds: CGRect = .zero
    private var lastTiltPoint: NSPoint?

    // MARK: - 子视图

    private lazy var overlayHost: NSHostingView<GuessYouLikeCardOverlayContent> = {
        let host = NSHostingView(
            rootView: GuessYouLikeCardOverlayContent(
                item: GuessYouLikeItem.mockItems()[0],
                onDetail: { _ in },
                onDownload: { _ in }
            )
        )
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        return host
    }()

    // MARK: - Hover 行为定制

    override var hoverScaleFactor: CGFloat { 1.02 }
    override var shouldAnimateBorderOnHover: Bool { false }
    override var shouldShowShadowOnHover: Bool { false }

    deinit {
        imageFadeObservation?.invalidate()
        imageFadeObservation = nil
    }

    override func applyTheme(isLightMode: Bool) {
        setNormalBorder(
            width: 0.5,
            color: isLightMode ? NSColor.black.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.14)
        )
    }

    override func setupContentLayout() {
        setCardCornerRadius(Layout.cornerRadius)
        setNormalBorder(width: 0.5, color: NSColor.white.withAlphaComponent(0.14))
        containerView.layer?.cornerCurve = .continuous
        borderLayer.cornerCurve = .continuous
        coverImageView.layer?.cornerCurve = .continuous
        coverImageView.layer?.cornerRadius = Layout.cornerRadius

        containerView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        coverImageView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor

        if let layer = view.layer {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.22
            layer.shadowRadius = 6
            layer.shadowOffset = CGSize(width: 0, height: -3)
            layer.allowsEdgeAntialiasing = true
        }

        overlayHost.translatesAutoresizingMaskIntoConstraints = true
        contentView.addSubview(overlayHost)
    }

    override func layoutContentFrames() {
        super.layoutContentFrames()
        let contentBounds = contentView.bounds
        guard contentBounds.width > 0, contentBounds.height > 0 else { return }

        // 仅当 bounds 真正改变时才重设 NSHostingView.frame，避免 hover 期间每帧触发布局回写
        if !boundsApproximatelyEqual(contentBounds, lastOverlayBounds) {
            lastOverlayBounds = contentBounds
            overlayHost.frame = contentBounds
        }

        let rootBounds = view.bounds
        if !boundsApproximatelyEqual(rootBounds, lastShadowBounds) {
            lastShadowBounds = rootBounds
            let radius = min(Layout.cornerRadius, min(rootBounds.width, rootBounds.height) / 2)
            view.layer?.shadowPath = CGPath(
                roundedRect: rootBounds,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
        }
    }

    private func boundsApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.5
            && abs(lhs.origin.y - rhs.origin.y) < 0.5
            && abs(lhs.size.width - rhs.size.width) < 0.5
            && abs(lhs.size.height - rhs.size.height) < 0.5
    }

    // MARK: - 复用

    override func prepareForReuse() {
        super.prepareForReuse()
        configuredItem = nil
        lastDealt = nil
        lastTiltPoint = nil
        onDetail = nil
        onDownload = nil
        resetCardPose()
    }

    /// 清掉发牌 / 倾斜动画与变换，恢复静态终态
    private func resetCardPose() {
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: Self.tiltAnimationKey)
        layer.removeAnimation(forKey: Self.dealTransformAnimationKey)
        layer.removeAnimation(forKey: Self.dealOpacityAnimationKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()
    }

    // MARK: - 配置

    func configure(
        item: GuessYouLikeItem,
        index: Int,
        dealt: Bool,
        onDetail: @escaping (GuessYouLikeItem) -> Void,
        onDownload: @escaping (GuessYouLikeItem) -> Void
    ) {
        self.onDetail = onDetail
        self.onDownload = onDownload

        let contentChanged = configuredItem != item
        if contentChanged {
            configuredItem = item
            overlayHost.rootView = GuessYouLikeCardOverlayContent(
                item: item,
                onDetail: { [weak self] current in self?.onDetail?(current) },
                onDownload: { [weak self] current in self?.onDownload?(current) }
            )

            let candidateURLs = item.previewCandidateURLs
            if candidateURLs.isEmpty {
                // 清空旧图并中断上一张图的在飞请求，防止复用或换批时残留旧封面
                loadImage(urls: [], targetSize: Self.cardSize, imageIdentity: item.deduplicationKey)
                coverImageView.image = nil
            } else {
                loadImage(
                    urls: candidateURLs,
                    targetSize: Self.cardSize,
                    imageIdentity: item.deduplicationKey
                )
            }
        }
        installImageFadeObservationIfNeeded()

        // 发牌：仅 dealt false→true 翻转时播放
        let previousDealt = lastDealt
        lastDealt = dealt
        if dealt {
            if previousDealt == false {
                runDealAnimation(index: index)
            } else {
                resetCardPose()
            }
        } else {
            applyHiddenDealPose(index: index)
        }
    }

    // MARK: - 首图淡入（纯 CA 图层动画，无 AppKit animator 开销）

    private func installImageFadeObservationIfNeeded() {
        guard imageFadeObservation == nil else { return }
        imageFadeObservation = coverImageView.observe(
            \.image,
            options: [.old, .new]
        ) { [weak self] imageView, change in
            guard self != nil else { return }
            MainActor.assumeIsolated {
                guard let layer = imageView.layer else { return }
                let newImage = change.newValue ?? nil
                let oldImage = change.oldValue ?? nil
                if newImage != nil, oldImage == nil {
                    layer.removeAnimation(forKey: Self.coverFadeAnimationKey)
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0.0
                    fade.toValue = 1.0
                    fade.duration = Layout.imageFadeDuration
                    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.opacity = 1.0
                    layer.add(fade, forKey: Self.coverFadeAnimationKey)
                } else if newImage == nil {
                    layer.removeAnimation(forKey: Self.coverFadeAnimationKey)
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.opacity = 1.0
                    CATransaction.commit()
                }
            }
        }
    }

    // MARK: - 发牌动画

    private static func dealStartTransform(index: Int) -> CATransform3D {
        let zDegrees: Double = index.isMultiple(of: 2) ? -16 : 16
        var t = CATransform3DMakeTranslation(
            0,
            Layout.dealHiddenOffset + CGFloat(index) * Layout.dealHiddenOffsetPerIndex,
            0
        )
        t = CATransform3DRotate(t, zDegrees * .pi / 180, 0, 0, 1)
        t = CATransform3DScale(t, 0.38, 0.38, 1)
        return t
    }

    private func applyHiddenDealPose(index: Int) {
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: Self.dealTransformAnimationKey)
        layer.removeAnimation(forKey: Self.dealOpacityAnimationKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = Self.dealStartTransform(index: index)
        layer.opacity = 0
        CATransaction.commit()
    }

    private func runDealAnimation(index: Int) {
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: Self.dealTransformAnimationKey)
        layer.removeAnimation(forKey: Self.dealOpacityAnimationKey)

        let startTransform = Self.dealStartTransform(index: index)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()

        let response = Layout.dealSpringResponse
        let dampingFraction = Layout.dealSpringDampingFraction
        let stiffness = pow(2 * Double.pi / response, 2)
        let damping = 4 * Double.pi * dampingFraction / response
        let beginTime = CACurrentMediaTime() + Double(index) * Layout.dealDelayPerIndex

        let transformSpring = CASpringAnimation(keyPath: "transform")
        transformSpring.fromValue = NSValue(caTransform3D: startTransform)
        transformSpring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        transformSpring.mass = 1
        transformSpring.stiffness = stiffness
        transformSpring.damping = damping
        transformSpring.initialVelocity = 0
        transformSpring.duration = max(response, transformSpring.settlingDuration)
        transformSpring.beginTime = beginTime
        transformSpring.fillMode = .backwards
        layer.add(transformSpring, forKey: Self.dealTransformAnimationKey)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0
        opacityAnim.toValue = 1
        opacityAnim.duration = 0.24
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        opacityAnim.beginTime = beginTime
        opacityAnim.fillMode = .backwards
        layer.add(opacityAnim, forKey: Self.dealOpacityAnimationKey)
    }

    // MARK: - Hover 3D 倾斜（节流更新）

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard isHovered else { return }
        let local = containerView.convert(event.locationInWindow, from: nil)
        if let last = lastTiltPoint,
           abs(local.x - last.x) < Layout.tiltMoveThreshold,
           abs(local.y - last.y) < Layout.tiltMoveThreshold {
            return
        }
        lastTiltPoint = local
        applyTiltTransform(tiltTransform(localPointInCard: local), animated: false)
    }

    override func hoverStateDidChange(_ hovering: Bool) {
        if !hovering {
            lastTiltPoint = nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshTiltFromMouseLocation(animated: true)
        }
    }

    private func refreshTiltFromMouseLocation(animated: Bool) {
        guard isHovered, let window = view.window else {
            lastTiltPoint = nil
            applyTiltTransform(CATransform3DIdentity, animated: animated)
            return
        }
        let locationInWindow = window.mouseLocationOutsideOfEventStream
        let local = containerView.convert(locationInWindow, from: nil)
        lastTiltPoint = local
        applyTiltTransform(tiltTransform(localPointInCard: local), animated: animated)
    }

    private func tiltTransform(localPointInCard point: NSPoint) -> CATransform3D {
        var size = containerView.bounds.size
        if size.width <= 0 || size.height <= 0 { size = Self.cardSize }
        let clampedX = min(max(point.x / size.width, 0), 1)
        let clampedY = min(max(point.y / size.height, 0), 1)
        let nx = (clampedX - 0.5) * 2
        let ny = (clampedY - 0.5) * 2
        let angleY = Double(nx * Layout.maxTiltAngle) * .pi / 180
        let angleX = -Double(ny * Layout.maxTiltAngle) * .pi / 180

        var t = CATransform3DIdentity
        t.m34 = -1.0 / Layout.perspectiveDistance
        t = CATransform3DRotate(t, angleY, 0, 1, 0)
        t = CATransform3DRotate(t, angleX, 1, 0, 0)
        return t
    }

    private func applyTiltTransform(_ transform: CATransform3D, animated: Bool) {
        guard let layer = view.layer else { return }
        guard layer.animation(forKey: Self.dealTransformAnimationKey) == nil else { return }

        if animated {
            let from = layer.presentation()?.transform ?? layer.transform
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            CATransaction.commit()

            let animation = CABasicAnimation(keyPath: "transform")
            animation.fromValue = NSValue(caTransform3D: from)
            animation.toValue = NSValue(caTransform3D: transform)
            animation.duration = Layout.hoverAnimationDuration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(animation, forKey: Self.tiltAnimationKey)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            CATransaction.commit()
        }
    }
}
