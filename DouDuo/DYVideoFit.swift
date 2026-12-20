import CoreGraphics
import Foundation

/// 铺满宽度。默认仍然打开：视频和屏幕同向时 Aspect Fill，异向时保持 Aspect Fit。
/// 播放容器始终铺满屏幕；关掉铺满后，内容缩小，四周露出已有的环境光。
enum DYVideoFit {
    static let preferenceKey = "douyin_autofit_v1"
    static let title = "铺满宽度"
    static let moreIdentifier = "douyin.quick.fit"
    /// 与原来的 @AppStorage 默认值一致。本热修不改默认缩放策略。
    static let defaultFillWidth = true
    /// 松手后临时捏合缩放必须回到 1，模式只由 fillWidth 决定。
    static let releasedScale: CGFloat = 1
    static let pinchFitBelow: CGFloat = 0.94
    static let pinchFillAbove: CGFloat = 1.06

    enum Surface: Equatable {
        /// 默认 / 简洁 / 极简，以及从作者、搜索、消息点开的列表播放器。
        case upstreamMore
        /// 经典模式顶栏「更多」。
        case classicMore
        /// 经典模式长按打开的视频设置。
        case classicOptions
        /// 全局设置页不重复放播放页开关。
        case settings
    }

    enum Presentation: Equatable {
        case aspectFill
        case aspectFit
    }

    static func showsLabeledControl(on surface: Surface) -> Bool {
        switch surface {
        // 维护者定：默认/简洁/极简右侧按钮栏「收藏」下面已有铺满按钮，「更多」里不再重复；
        // 只有经典模式（顶栏更多 + 长按面板）放这个开关
        case .classicMore, .classicOptions: true
        case .upstreamMore, .settings: false
        }
    }

    /// 经典、概念走顶栏更多；其余界面模式走播放页更多（本文件单独参与脚本测试，不引用 DDChromeMode）。
    static func moreSurface(for chromeMode: String) -> Surface {
        chromeMode == "duoClassic" || chromeMode == "concept" ? .classicMore : .upstreamMore
    }

    static func storedFillWidth(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: preferenceKey) != nil else { return defaultFillWidth }
        return defaults.bool(forKey: preferenceKey)
    }

    static func setFillWidth(_ fill: Bool, in defaults: UserDefaults) {
        defaults.set(fill, forKey: preferenceKey)
    }

    /// 捏合收拢提交完整画面，捏开展开提交铺满。死区内返回 nil，不改偏好。
    static func pinchCommit(magnitude: CGFloat) -> Bool? {
        if magnitude < pinchFitBelow { return false }
        if magnitude > pinchFillAbove { return true }
        return nil
    }

    /// 只有正常结束的捏合才通知页面。取消或失败不写偏好。
    static func applyPinchEnd(magnitude: CGFloat, endedNormally: Bool, notify: ((Bool) -> Void)?) {
        guard endedNormally, let fill = pinchCommit(magnitude: magnitude) else { return }
        notify?(fill)
    }

    static func sameOrientation(videoAspect: Double, screenAspect: Double) -> Bool {
        (videoAspect < 1) == (screenAspect < 1)
    }

    static func presentation(fillWidth: Bool, videoAspect: Double, screenAspect: Double) -> Presentation {
        (fillWidth && sameOrientation(videoAspect: videoAspect, screenAspect: screenAspect)) ? .aspectFill : .aspectFit
    }

    /// 全屏容器不变。Fit 时返回居中内容尺寸，短边留给环境光。
    static func contentSize(container: CGSize, videoAspect: Double, fillWidth: Bool) -> CGSize {
        guard container.width.isFinite, container.height.isFinite, container.width > 1, container.height > 1 else { return container }
        let screenAspect = container.width / container.height
        let aspect = (videoAspect.isFinite && videoAspect > 0) ? videoAspect : screenAspect
        guard presentation(fillWidth: fillWidth, videoAspect: aspect, screenAspect: screenAspect) == .aspectFit else {
            return container
        }
        if aspect > screenAspect {
            return CGSize(width: container.width, height: container.width / aspect)
        }
        return CGSize(width: container.height * aspect, height: container.height)
    }

    /// 完整画面（Fit）时上下留边：画面上沿的留边占总留边的比例。0.5 是正中，小于 0.5 偏上。
    static let fitTopGapRatio: CGFloat = 0.38

    /// 竖屏直板机上，Fit 画面（横屏视频、关掉铺满的竖视频）不放正中而是偏上，视觉重心和抖音一致。
    /// 返回需要额外加的 y 偏移（向上为负）；铺满、横屏窗口、Duo 的合屏/半折窗格不偏移。
    static func fitVerticalBias(viewport: CGSize, fitted: CGSize, isDuo: Bool) -> CGFloat {
        guard !isDuo, viewport.height > viewport.width, fitted.width > 0, fitted.height > 0 else { return 0 }
        let slack = viewport.height - fitted.height
        guard slack > 2 else { return 0 }
        return slack * (fitTopGapRatio - 0.5)
    }

    /// Keep the pager and player at their original size while moving the rendered image.
    static func commentPlacement(viewport: CGRect, fitted: CGSize, target: CGRect?) -> (scale: CGFloat, offset: CGSize) {
        guard let target,
              target.width.isFinite, target.height.isFinite, target.width > 0, target.height > 0,
              viewport.midX.isFinite, viewport.midY.isFinite,
              fitted.width.isFinite, fitted.height.isFinite, fitted.width > 0, fitted.height > 0 else { return (1, .zero) }
        let scale = min(1, target.width / fitted.width, target.height / fitted.height)
        guard scale.isFinite, scale > 0 else { return (1, .zero) }
        let centerY = target.minY + fitted.height * scale / 2
        return (scale, CGSize(width: target.midX - viewport.midX, height: centerY - viewport.midY))
    }

    /// VLC 先按等比 fit 画，再只在需要铺满时放大。Fit 的倍数是 1。
    static func vlcScale(fillWidth: Bool, videoAspect: Double, screenAspect: Double) -> CGFloat {
        guard videoAspect.isFinite, screenAspect.isFinite, videoAspect > 0, screenAspect > 0 else { return 1 }
        guard presentation(fillWidth: fillWidth, videoAspect: videoAspect, screenAspect: screenAspect) == .aspectFill else { return 1 }
        let scale = max(screenAspect / videoAspect, videoAspect / screenAspect)
        return scale.isFinite && scale > 0 ? CGFloat(scale) : 1
    }

    /// 推荐流按横屏还是竖屏选片：半折叠时横竖反过来。
    /// 竖拿半折（视频在上半块，是横的）→ 横屏；横拿半折（视频在左半块，是竖的）→ 竖屏；没半折看窗口宽高。
    static func feedPlaysLandscape(window: CGSize, halfFolded: Bool) -> Bool {
        let landscapeWindow = window.width > window.height
        return halfFolded ? !landscapeWindow : landscapeWindow
    }
}
