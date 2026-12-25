import SwiftUI
import UIKit

/// 双击点赞的爱心：直接画在接收点击的那个视图里，坐标就是手势自己的坐标，不经过窗口换算
/// （Duo 展开后窗口坐标和页面坐标对不上，换算会错位）。
@MainActor enum DYLikeBurst {
    /// 点赞后这段时间内再点一下，继续冒爱心，不当成单击暂停
    static let chain: TimeInterval = 0.6
    private static let side: CGFloat = 120

    static func pop(in host: UIView, at point: CGPoint) {
        let haptic = UIImpactFeedbackGenerator(style: .medium, view: host)
        haptic.impactOccurred(at: point)

        let heart = DYLikeHeartView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        // 手指会挡住触点，爱心往上抬一点，露在指尖上方
        heart.center = CGPoint(x: point.x, y: point.y - side * 0.3)
        let tilt = CGAffineTransform(rotationAngle: CGFloat.random(in: -0.42...0.42))
        heart.transform = tilt.scaledBy(x: 1.7, y: 1.7)
        heart.alpha = 0
        host.addSubview(heart)
        UIView.animateKeyframes(withDuration: 1.0, delay: 0, options: [.calculationModeCubic]) {
            // 砸下来 → 回弹 → 停一下 → 放大上飘、淡出
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.06) { heart.alpha = 1 }
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.13) { heart.transform = tilt.scaledBy(x: 0.85, y: 0.85) }
            UIView.addKeyframe(withRelativeStartTime: 0.13, relativeDuration: 0.09) { heart.transform = tilt.scaledBy(x: 1.08, y: 1.08) }
            UIView.addKeyframe(withRelativeStartTime: 0.22, relativeDuration: 0.08) { heart.transform = tilt }
            UIView.addKeyframe(withRelativeStartTime: 0.55, relativeDuration: 0.45) {
                heart.transform = tilt.scaledBy(x: 2, y: 2)
                heart.center.y -= 90
                heart.alpha = 0
            }
        } completion: { _ in heart.removeFromSuperview() }
    }
}

private final class DYLikeHeartView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let gradient = layer as! CAGradientLayer
        gradient.colors = [UIColor(red: 1, green: 0.42, blue: 0.5, alpha: 1).cgColor,
                           UIColor(red: 1, green: 0.13, blue: 0.32, alpha: 1).cgColor]
        gradient.startPoint = CGPoint(x: 0.3, y: 0)
        gradient.endPoint = CGPoint(x: 0.7, y: 1)
        let shape = UIImageView(image: UIImage(systemName: "heart.fill"))
        shape.contentMode = .scaleAspectFit
        shape.frame = bounds
        mask = shape
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 给 SwiftUI 手势用的画布：盖在挂手势的那个视图上，两者左上角重合，手势的 .local 坐标可以直接用。
@MainActor final class DYLikeBurstCanvas {
    fileprivate weak var view: UIView?
    private var lastPop = Date.distantPast
    /// 正在连点
    var chaining: Bool { Date().timeIntervalSince(lastPop) < DYLikeBurst.chain }
    func pop(at point: CGPoint) {
        lastPop = Date()
        if let view { DYLikeBurst.pop(in: view, at: point) }
    }
}

struct DYLikeBurstSurface: UIViewRepresentable {
    let canvas: DYLikeBurstCanvas
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        canvas.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { canvas.view = view }
}
