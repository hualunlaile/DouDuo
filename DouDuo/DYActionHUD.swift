import SwiftUI
import UIKit

/// 轻提示：复制链接、开关静音等「点了没别的变化」的操作，在屏幕中间偏上弹一个小胶囊 + 轻震。
/// 挂在独立的透明窗口里：转发面板、更多菜单这些 sheet / 浮层盖在上面时也看得见；不接触摸，不挡操作。
@MainActor enum DYActionHUD {
    private static var window: UIWindow?
    private static var model = DYActionHUDModel()
    private static var hideTask: Task<Void, Never>?

    /// 显示一句提示（icon 为 SF Symbol 名）。连点时新提示直接替换旧的，计时重来。
    static func show(_ text: String, icon: String = "checkmark.circle.fill", haptic: Bool = true, duration: Double = 1.6) {
        install()
        if haptic { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) {
            model.text = text
            model.icon = icon
            model.visible = true
            model.tick &+= 1
        }
        DYLiveModel.log("DDHUD \(text)")
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.18)) { model.visible = false }
            // 收完再把窗口藏起来：最上层的全屏窗口决定状态栏显不显示，一直挂着会把沉浸 / 概念模式藏掉的时间信号顶出来
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            window?.isHidden = true
        }
    }

    /// 开关类操作：「静音 已开启 / 已关闭」
    static func toggled(_ title: String, _ on: Bool) {
        show("\(title) \(on ? "已开启" : "已关闭")", icon: on ? "checkmark.circle.fill" : "circle.slash")
    }

    private static func install() {
        if let window, window.windowScene?.activationState == .foregroundActive {
            (window.rootViewController as? DYHUDHostingController)?.setNeedsStatusBarAppearanceUpdate()
            window.isHidden = false
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let w = DYPassthroughWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.backgroundColor = .clear
        let host = DYHUDHostingController(rootView: DYActionHUDView(model: model))
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }
}

@MainActor @Observable final class DYActionHUDModel {
    var text = ""
    var icon = "checkmark.circle.fill"
    var visible = false
    var tick = 0
}

/// 提示窗口在最上层时由它回答状态栏：跟着主界面的策略走（沉浸 / 直播间 / 概念播放时藏），不自作主张显示
private final class DYHUDHostingController: UIHostingController<DYActionHUDView> {
    override var prefersStatusBarHidden: Bool { DDStatusBarPolicy.shared.hidden }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .none }
}

/// 不接任何触摸：点按全部落到下面的 App 窗口
private final class DYPassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

struct DYActionHUDView: View {
    let model: DYActionHUDModel
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        GeometryReader { geo in
            if model.visible {
                HStack(spacing: 8) {
                    Image(systemName: model.icon).font(.system(size: 16, weight: .semibold))
                    Text(model.text).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                }
                .foregroundStyle(theme.media.onMedia.color(for: scheme))
                .padding(.horizontal, 18).padding(.vertical, 11)
                .background(Capsule().fill(.black.opacity(0.72)))
                .themeShadow(.mediaLabel)
                .id(model.tick)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .position(x: geo.size.width / 2, y: geo.size.height * 0.42)
                .accessibilityIdentifier("douyin.hud")
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}
