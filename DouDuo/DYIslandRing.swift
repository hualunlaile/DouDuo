import SwiftUI
import UIKit

/// 沉浸模式：播放进度画成一圈彩虹，套在灵动岛 / Duo 外屏前摄外面（跟导航胶囊外圈同一种彩虹）。
/// 刘海屏、Duo 展开大屏（平时没有挖孔）不画。
/// Duo 专属的状态栏（时间 / 电池）设置
enum DYDuoStatusPrefs {
    /// 外屏播放时也显示时间 / 电池（关 = 沉浸、概念模式播放时照旧藏起来）
    static let outerShowKey = "douyin_duo_outer_status_v1"
    /// 概念模式右缘胶囊对齐系统时间 / 电池那一列：外屏、内屏各一个开关
    static let alignOuterKey = "douyin_duo_align_outer_v1"
    static let alignInnerKey = "douyin_duo_align_inner_v1"
    /// 直板机：沉浸模式播放时藏时间 / 电池（默认关，Duo 不用这个开关）
    static let barImmersiveHideKey = "douyin_bar_immersive_hide_status_v1"
    static var outerShow: Bool { UserDefaults.standard.object(forKey: outerShowKey) as? Bool ?? false }
}

enum DYCameraCutout {
    /// 设置「灵动岛进度圈」
    static let key = "douyin_island_ring_v1"

    /// 挖孔在 g 自己坐标系里的位置；没有就 nil
    @MainActor static func find(in g: GeometryProxy) -> CGRect? {
        let bounds = CGRect(origin: .zero, size: g.size)
        if #available(iOS 27.1, *) {
            // Duo 外屏：系统给出前摄挖孔（小圆，约 37pt）；同时给的整条状态栏竖带太大，跳过
            for r in g.reservedRegions(kind: .occlusion) where r.isActive {
                let f = r.frame
                if f.width > 8, f.height > 8, f.width < 70, f.height < 70, f.intersects(bounds) { return f }
            }
        }
        if DYDuoMetrics.isDuoHardware { return nil }
        guard let island = islandInWindow() else { return nil }
        let origin = g.frame(in: .global).origin
        let f = island.offsetBy(dx: -origin.x, dy: -origin.y)
        return f.intersects(bounds) ? f : nil
    }

    /// 灵动岛在窗口里的位置。系统公开接口在直板机上只报整条状态栏，
    /// 这里读屏幕描述里的排除区（竖屏坐标，读不到就不画），再转到当前界面方向。
    /// 刘海屏的排除区贴着屏幕顶边，不是浮着的药丸，不算。
    @MainActor static func islandInWindow() -> CGRect? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.keyWindow != nil }),
              let window = scene.keyWindow else { return nil }
        let screen = scene.screen
        guard screen.responds(to: NSSelectorFromString("_exclusionArea")),
              let shape = screen.value(forKey: "_exclusionArea") as AnyObject?,
              shape.responds(to: NSSelectorFromString("rect")),
              let rect = (shape.value(forKey: "rect") as? NSValue)?.cgRectValue else { return nil }
        guard rect.minY > 4, rect.width > rect.height * 2, rect.height > 20, rect.height < 50 else { return nil }
        // 药丸只有一百多 pt 宽、居中；系统若把整条状态栏当排除区报回来（又宽又贴满屏宽），
        // 画出去就是一个横跨整屏的空胶囊圈，宁可不画
        let portrait = screen.fixedCoordinateSpace.bounds
        guard rect.width < 220, abs(rect.midX - portrait.midX) < 24 else { return nil }
        return window.convert(rect, from: screen.fixedCoordinateSpace)
    }
}

/// 套在挖孔外面的彩虹进度圈：离挖孔 3pt，比导航胶囊外圈粗、亮一些（贴着黑色灵动岛才看得清）
struct DYIslandProgressRing: View {
    static let gap: CGFloat = 3
    static let lineWidth: CGFloat = 2.5
    @ObservedObject private var progress = DDRailProgress.shared
    var body: some View {
        GeometryReader { g in
            if let hole = DYCameraCutout.find(in: g) {
                let pad = Self.gap + Self.lineWidth / 2
                let box = hole.insetBy(dx: -pad, dy: -pad)
                DYIslandRainbowStroke(fraction: max(progress.fraction, 0.004), seeking: progress.seeking)
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX, y: box.midY)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("douyin.island.progress")
        .accessibilityValue("\(Int(progress.fraction * 100))%")
    }
}

private struct DYIslandRainbowStroke: UIViewRepresentable {
    let fraction: Double
    let seeking: Bool
    func makeUIView(context: Context) -> DYRainbowCapsuleView {
        let v = DYRainbowCapsuleView()
        v.setStyle(width: DYIslandProgressRing.lineWidth, line: 0.95, glow: 0.3, track: 0.16)
        return v
    }
    func updateUIView(_ v: DYRainbowCapsuleView, context: Context) {
        v.setSeeking(seeking)
        v.set(fraction)
    }
}
