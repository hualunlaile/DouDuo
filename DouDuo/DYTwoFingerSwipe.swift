import CoreGraphics
import Foundation

/// 双指滑动：判方向 + 决定做什么。纯逻辑，不碰 UIKit，单元测试直接编这个文件。
///
/// 规则：
/// - 上滑：打开当前视频作者的主页
/// - 下滑：主页开着时收起主页；否则进入 / 退出沉浸
/// - 左滑 / 右滑：在现有分类顺序里切换（左滑去下一个，右滑回上一个，到头不循环）
///
/// 每个方向可以在设置里改成别的动作（见 Choice），默认保持上面的规则。
///
/// 识别器挂在窗口上、只认两根手指，单指操作完全不受影响。
/// 和播放器的双指捏合（铺满 / 适应）共用两根手指：两指间距基本不变、整体平移够远，才算滑动；
/// 认定是滑动的那一刻，宿主把同一条触摸链上的捏合、分页滚动、单指拖动取消掉（捏合会还原缩放，不提交铺满）。
enum DYTwoFingerSwipe {
    enum Direction: Equatable { case up, down, left, right }

    enum Action<Tab: Equatable>: Equatable {
        case openAuthor
        case closeAuthor
        case toggleImmersive
        case toggleComments
        case switchTab(Tab)
        case none
    }

    /// 松手判方向的距离（pt）。
    static let commitDistance: CGFloat = 60
    /// 距离不够但够快也算：快速轻扫。
    static let flickDistance: CGFloat = 28
    static let flickVelocity: CGFloat = 500
    /// 过程里提前认定为滑动的距离（让捏合尽早放手）。
    static let claimDistance: CGFloat = 32
    /// 主方向要比另一方向大这么多倍才算，斜着划不触发。
    static let dominance: CGFloat = 1.3
    /// 两指间距变化在这个范围内才算平移；超出就是捏合。
    static let spreadRange: ClosedRange<CGFloat> = 0.8...1.25

    static func axis(_ t: CGPoint) -> Direction? {
        guard t.x.isFinite, t.y.isFinite, t.x != 0 || t.y != 0 else { return nil }
        let ax = abs(t.x), ay = abs(t.y)
        if ax >= ay * dominance { return t.x < 0 ? .left : .right }
        if ay >= ax * dominance { return t.y < 0 ? .up : .down }
        return nil
    }

    /// 过程中：够远、间距稳定、方向明确 → 认定是滑动。
    static func claims(translation t: CGPoint, spreadRatio: CGFloat) -> Bool {
        guard spreadRange.contains(spreadRatio), axis(t) != nil else { return false }
        return max(abs(t.x), abs(t.y)) >= claimDistance
    }

    /// 松手：返回方向；不算滑动返回 nil。
    static func direction(translation t: CGPoint, velocity v: CGPoint, spreadRatio: CGFloat) -> Direction? {
        guard spreadRange.contains(spreadRatio), let dir = axis(t) else { return nil }
        let dist: CGFloat, speed: CGFloat
        switch dir {
        case .left, .right: dist = abs(t.x); speed = abs(v.x)
        case .up, .down: dist = abs(t.y); speed = abs(v.y)
        }
        if dist >= commitDistance { return dir }
        if dist >= flickDistance && speed >= flickVelocity { return dir }
        return nil
    }

    /// 某个方向在设置里选的动作。standard = 上面的默认规则。
    enum Choice: String, CaseIterable, Identifiable {
        case standard, comments, author, immersive, none
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: return "默认"
            case .comments: return "打开评论（再滑收起）"
            case .author: return "打开 / 收起作者主页"
            case .immersive: return "进入 / 退出沉浸"
            case .none: return "不响应"
            }
        }
    }

    static func storageKey(_ dir: Direction) -> String {
        switch dir {
        case .up: return "douyin_two_finger_up_v1"
        case .down: return "douyin_two_finger_down_v1"
        case .left: return "douyin_two_finger_left_v1"
        case .right: return "douyin_two_finger_right_v1"
        }
    }

    static func choice(for dir: Direction, defaults: UserDefaults = .standard) -> Choice {
        defaults.string(forKey: storageKey(dir)).flatMap(Choice.init(rawValue:)) ?? .standard
    }

    /// 方向 → 动作。order 是当前界面已有的分类顺序（不改）。
    static func action<Tab: Equatable>(_ dir: Direction, authorOpen: Bool, current: Tab, order: [Tab],
                                       choice: Choice = .standard) -> Action<Tab> {
        switch choice {
        case .standard: break
        case .comments: return .toggleComments
        case .author: return authorOpen ? .closeAuthor : .openAuthor
        case .immersive: return authorOpen ? .none : .toggleImmersive
        case .none: return .none
        }
        if authorOpen { return dir == .down ? .closeAuthor : .none }
        switch dir {
        case .up: return .openAuthor
        case .down: return .toggleImmersive
        case .left, .right:
            guard let i = order.firstIndex(of: current) else { return .none }
            let j = dir == .left ? i + 1 : i - 1
            guard order.indices.contains(j) else { return .none }
            return .switchTab(order[j])
        }
    }
}

/// 当前屏幕上正在播的那条视频（推荐 / 关注都会登记），双指上滑打开它的作者。
@MainActor
enum DYTwoFingerCurrentVideo {
    static var author: DYAweme.Author?
    static var video: DYAweme?
}
