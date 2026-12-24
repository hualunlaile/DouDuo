import SwiftUI
import UIKit

// MARK: - 全家共用的「更多」对话框

/// 所有模式的「更多」都弹这一个：和概念导航胶囊的「更多」同一个样子（玻璃底、三列图标格、尖角指着按钮）。
/// 挂在独立窗口里，任何模式、任何位置的「更多」按钮都能弹，不受所在视图裁剪。
/// 按钮在屏幕右侧：对话框放按钮左边、尖角指过去；按钮在左边 / 底栏：放按钮上方。
@MainActor enum DYMoreBubble {
    private static var window: UIWindow?
    private static let model = DYMoreBubbleModel()

    static func toggle(anchor: CGRect, title: String = "更多", items: @escaping () -> [DYConceptMoreItem]) {
        if model.open { close(); return }
        install()
        model.anchor = anchor
        model.title = title
        model.provider = items
        model.items = items()
        window?.isHidden = false
        DYLiveModel.log("DDMORE open n=\(model.items.count)")
        withAnimation(.spring(response: 0.34, dampingFraction: 0.55)) { model.open = true }
    }

    static func close() {
        guard model.open else { return }
        withAnimation(.easeIn(duration: 0.16)) { model.open = false }
        Task {
            try? await Task.sleep(for: .milliseconds(220))
            if !model.open { window?.isHidden = true }
        }
    }

    /// 开关类格子点完：按新状态重画（开关留着面板方便连着调）
    static func refresh() {
        guard let p = model.provider else { return }
        model.items = p()
    }

    private static func install() {
        if let window, window.windowScene?.activationState == .foregroundActive { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert - 1   // 轻提示（.alert + 1）仍在它上面
        w.backgroundColor = .clear
        let host = DYMoreBubbleHost(rootView: DYMoreBubbleView(model: model))
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = true
        window = w
    }
}

@MainActor @Observable final class DYMoreBubbleModel {
    var open = false
    var anchor: CGRect = .zero
    var title = "更多"
    var items: [DYConceptMoreItem] = []
    @ObservationIgnored var provider: (() -> [DYConceptMoreItem])?
}

/// 对话框窗口在最上层时由它回答状态栏：跟着主界面的策略走
private final class DYMoreBubbleHost: UIHostingController<DYMoreBubbleView> {
    override var prefersStatusBarHidden: Bool { DDStatusBarPolicy.shared.hidden }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .none }
}

struct DYMoreBubbleView: View {
    let model: DYMoreBubbleModel
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    private static var width: CGFloat { DYConceptMetrics.moreTile * 3 + 6 * 2 + 28 }

    var body: some View {
        GeometryReader { geo in
            let a = model.anchor
            let side = a.midX > geo.size.width * 0.6
            let tail: CGFloat = side ? DYConceptMetrics.bubbleTail : 0
            let w = Self.width + tail
            // 右侧：尖角对着按钮中线；放不下就整体往上挪
            let bottomY = side ? min(geo.size.height - 8, a.midY + DYConceptMetrics.bubbleTailBottom) : a.minY - 8
            let tailBottom = side ? bottomY - a.midY : 0
            let x = side ? a.minX - 4 - w : min(max(8, a.midX - w / 2), geo.size.width - w - 8)
            ZStack(alignment: .bottomLeading) {
                if model.open {
                    Color.black.opacity(0.18)
                        .contentShape(Rectangle())
                        .onTapGesture { DYMoreBubble.close() }
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    panel(tail: tail, tailBottom: tailBottom)
                        .frame(width: w)
                        .frame(maxHeight: max(160, bottomY - 8), alignment: .bottom)
                        .padding(.leading, max(0, x))
                        .padding(.bottom, max(0, geo.size.height - bottomY))
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.1, anchor: side ? .bottomTrailing : .bottom).combined(with: .opacity),
                            removal: .scale(scale: 0.3, anchor: side ? .bottomTrailing : .bottom).combined(with: .opacity)))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
        }
        .ignoresSafeArea()
        .sensoryFeedback(trigger: model.open) { _, open in
            open ? .impact(weight: .medium, intensity: 0.8) : .impact(weight: .light, intensity: 0.5)
        }
    }

    private func panel(tail: CGFloat, tailBottom: CGFloat) -> some View {
        let columns = Array(repeating: GridItem(.fixed(DYConceptMetrics.moreTile), spacing: 6), count: 3)
        return VStack(alignment: .trailing, spacing: 10) {
            HStack {
                Text(model.title).font(.headline).foregroundStyle(theme.media.onMedia.color(for: scheme))
                Spacer()
                Button { DYMoreBubble.close() } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                        .frame(width: 30, height: 30).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起")
                .accessibilityIdentifier("douyin.more.close")
            }
            .padding(.leading, 6)
            // 矮屏（横屏）放不下全部格子时可以上下滑
            ViewThatFits(in: .vertical) {
                grid(columns)
                ScrollView { grid(columns) }.scrollIndicators(.visible)
            }
        }
        .padding(14)
        .padding(.trailing, tail)
        .glassEffect(.regular.tint(Color.black.opacity(0.6)),
                     in: DYSpeechBubble(radius: 26, tail: tail, tailBottom: tailBottom))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.morePanel")
    }

    private func grid(_ columns: [GridItem]) -> some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(model.items) { item in tile(item) }
        }
    }

    private func tile(_ item: DYConceptMoreItem) -> some View {
        let on = item.isOn == true
        let accent = theme.accent.color(for: scheme)
        return Button {
            if item.closes { DYMoreBubble.close() }
            item.action()
            if let was = item.isOn, !DYConceptMoreItem.selfAnnouncing.contains(item.id) { DYActionHUD.toggled(item.title, !was) }
            if !item.closes { DispatchQueue.main.async { DYMoreBubble.refresh() } }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: item.icon)
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .foregroundStyle(on ? accent : theme.media.onMedia.color(for: scheme))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(on ? accent.opacity(0.22) : theme.media.onMedia.color(for: scheme).opacity(0.1)))
                Text(item.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.media.onMedia.color(for: scheme).opacity(on ? 1 : 0.85))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: DYConceptMetrics.moreTile, height: 74)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.isOn.map { $0 ? "开" : "关" } ?? "")
        .accessibilityIdentifier(item.id)
    }
}

/// 弹 DYMoreBubble 的按钮：记住自己在屏幕上的位置，对话框的尖角指着它
struct DYMoreBubbleButton<Label: View>: View {
    var id = "douyin.more"
    var title = "更多"
    let items: () -> [DYConceptMoreItem]
    @ViewBuilder let label: () -> Label
    @State private var frame: CGRect = .zero
    var body: some View {
        Button { DYMoreBubble.toggle(anchor: frame, title: title, items: items) } label: { label() }
            .buttonStyle(.plain)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
            .accessibilityLabel("更多")
            .accessibilityIdentifier(id)
    }
}
