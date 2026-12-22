#!/usr/bin/env python3
"""双指滑动：方向判定 + 动作（上=作者主页，下=收起主页/沉浸，左右=按现有顺序切分类）。

Run: python3 scripts/test_two_finger_swipe.py -v
不联网，也不启动模拟器：直接编 DYTwoFingerSwipe.swift 的纯逻辑部分。
"""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "DouDuo/DYTwoFingerSwipe.swift"
FEED = ROOT / "DouDuo/DouyinFeedView.swift"
HOST = ROOT / "DouDuo/DYTwoFingerSwipeHost.swift"
GUIDE = ROOT / "DouDuo/DYGestureGuide.swift"

MAIN = r'''
import CoreGraphics
import Foundation
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL " + name); exit(1) } }
typealias S = DYTwoFingerSwipe
let zero = CGPoint.zero
// 方向
check(S.direction(translation: CGPoint(x: 0, y: -80), velocity: zero, spreadRatio: 1) == .up, "上滑")
check(S.direction(translation: CGPoint(x: 0, y: 80), velocity: zero, spreadRatio: 1) == .down, "下滑")
check(S.direction(translation: CGPoint(x: -80, y: 5), velocity: zero, spreadRatio: 1) == .left, "左滑")
check(S.direction(translation: CGPoint(x: 80, y: -5), velocity: zero, spreadRatio: 1) == .right, "右滑")
check(S.direction(translation: CGPoint(x: 70, y: 70), velocity: zero, spreadRatio: 1) == nil, "斜着不算")
check(S.direction(translation: CGPoint(x: 0, y: -20), velocity: CGPoint(x: 0, y: -2000), spreadRatio: 1) == nil, "太短再快也不算")
check(S.direction(translation: CGPoint(x: 0, y: -35), velocity: CGPoint(x: 0, y: -900), spreadRatio: 1) == .up, "快速轻扫算")
check(S.direction(translation: CGPoint(x: 0, y: -35), velocity: CGPoint(x: 0, y: -200), spreadRatio: 1) == nil, "短又慢不算")
check(S.direction(translation: CGPoint(x: 0, y: -100), velocity: zero, spreadRatio: 1.6) == nil, "两指张开=捏合，不算滑动")
check(S.direction(translation: CGPoint(x: 0, y: -100), velocity: zero, spreadRatio: 0.6) == nil, "两指捏拢=捏合，不算滑动")
check(S.claims(translation: CGPoint(x: 0, y: 40), spreadRatio: 1.05), "过程中够远就认定")
check(!S.claims(translation: CGPoint(x: 0, y: 40), spreadRatio: 1.5), "捏合过程不认定")
check(!S.claims(translation: CGPoint(x: 0, y: 10), spreadRatio: 1), "太近不认定")
// 动作（顺序是界面现有的，不改）
enum T: Equatable { case follow, recommend, live }
let upstream: [T] = [.follow, .recommend, .live]     // 默认 / 简洁 / 极简
let classic: [T] = [.follow, .live, .recommend]      // 经典频道条
check(S.action(.up, authorOpen: false, current: T.recommend, order: upstream) == .openAuthor, "上滑开作者")
check(S.action(.down, authorOpen: false, current: T.recommend, order: upstream) == .toggleImmersive, "下滑沉浸")
check(S.action(.down, authorOpen: true, current: T.recommend, order: upstream) == .closeAuthor, "主页开着下滑收起")
check(S.action(.up, authorOpen: true, current: T.recommend, order: upstream) == .none, "主页开着上滑不动")
check(S.action(.left, authorOpen: true, current: T.recommend, order: upstream) == .none, "主页开着左右不切分类")
check(S.action(.left, authorOpen: false, current: T.recommend, order: upstream) == .switchTab(.live), "默认：推荐左滑→直播")
check(S.action(.right, authorOpen: false, current: T.recommend, order: upstream) == .switchTab(.follow), "默认：推荐右滑→关注")
check(S.action(.left, authorOpen: false, current: T.live, order: upstream) == .none, "默认：最后一个不循环")
check(S.action(.right, authorOpen: false, current: T.follow, order: upstream) == .none, "默认：第一个不循环")
check(S.action(.left, authorOpen: false, current: T.follow, order: classic) == .switchTab(.live), "经典：关注左滑→直播")
check(S.action(.left, authorOpen: false, current: T.live, order: classic) == .switchTab(.recommend), "经典：直播左滑→推荐")
check(S.action(.right, authorOpen: false, current: T.recommend, order: classic) == .switchTab(.live), "经典：推荐右滑→直播")
// 自定义：每个方向可改动作
check(S.action(.up, authorOpen: false, current: T.recommend, order: upstream, choice: .comments) == .toggleComments, "自定义：上滑开关评论")
check(S.action(.down, authorOpen: true, current: T.recommend, order: upstream, choice: .comments) == .toggleComments, "自定义：主页开着也能开关评论")
check(S.action(.left, authorOpen: false, current: T.recommend, order: upstream, choice: .immersive) == .toggleImmersive, "自定义：左滑沉浸")
check(S.action(.right, authorOpen: false, current: T.recommend, order: upstream, choice: .author) == .openAuthor, "自定义：右滑开作者")
check(S.action(.right, authorOpen: true, current: T.recommend, order: upstream, choice: .author) == .closeAuthor, "自定义：主页开着再滑收起")
check(S.action(.up, authorOpen: false, current: T.recommend, order: upstream, choice: .none) == .none, "自定义：不响应")
check(S.action(.left, authorOpen: false, current: T.recommend, order: upstream, choice: .standard) == .switchTab(.live), "自定义：默认等同原规则")
let d = UserDefaults(suiteName: "two-finger-test")!
d.removePersistentDomain(forName: "two-finger-test")
check(S.choice(for: .up, defaults: d) == .standard, "没设置过 = 默认")
d.set("comments", forKey: S.storageKey(.up))
check(S.choice(for: .up, defaults: d) == .comments, "读出设置")
d.set("乱码", forKey: S.storageKey(.up))
check(S.choice(for: .up, defaults: d) == .standard, "未知值回落默认")
check(Set([S.Direction.up, .down, .left, .right].map(S.storageKey)).count == 4, "四个方向 key 各不相同")
print("DYTwoFingerSwipe passed")
'''


def strip_app_types(src: str) -> str:
    """去掉依赖 App 类型（DYAweme）的登记块，只留纯逻辑。"""
    i = src.find("/// 当前屏幕上正在播的那条视频")
    return src[:i] if i >= 0 else src


class TwoFingerSwipeTests(unittest.TestCase):
    def test_logic(self):
        with tempfile.TemporaryDirectory(prefix="douduo-two-finger-") as tmp:
            lib = Path(tmp) / "swipe.swift"
            lib.write_text(strip_app_types(SRC.read_text(encoding="utf-8")))
            main = Path(tmp) / "main.swift"
            main.write_text(MAIN)
            binary = Path(tmp) / "two-finger"
            built = subprocess.run(["swiftc", str(lib), str(main), "-o", str(binary)], capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr[-1500:])
            run = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("passed", run.stdout)

    def test_wired_into_both_home_screens(self):
        feed = FEED.read_text(encoding="utf-8")
        self.assertEqual(feed.count(".dyTwoFingerSwipe(enabled: twoFingerEnabled)"), 2,
                         "默认/简洁/极简 和 经典 两个首页都要挂双指滑动")
        # 经典按经典频道条的顺序；默认按 DYTab 现有顺序。顺序不能自己另写一份
        self.assertIn("order: DYClassicChannelDrag.order", feed)
        self.assertIn("order: DYTab.allCases", feed)
        # 直播间里不接双指（直播间有自己的手势）
        self.assertRegex(feed, r"twoFingerEnabled: Bool \{[^}]*live\.entered", "默认模式：进了直播间不接双指")
        self.assertRegex(feed, r"twoFingerEnabled: Bool \{[^}]*liveRoomOpen", "经典模式：进了直播间不接双指")

    def test_wired_into_list_player(self):
        """点进去的视频（作者主页 / 搜索 / 分享）也能双指进沉浸，且首页不跟着响应。"""
        feed = FEED.read_text(encoding="utf-8")
        extras = (ROOT / "DouDuo/DouyinExtras.swift").read_text(encoding="utf-8")
        player = extras[extras.index("struct DYListPlayer: View"):]
        self.assertIn(".dyTwoFingerSwipe(enabled: twoFingerEnabled) { handleTwoFinger($0) }", player)
        self.assertIn("DYImmersiveState.shared.listPages.last == pageID", player, "只有最上面那层响应")
        self.assertEqual(feed.count("DYImmersiveState.shared.listPages.isEmpty"), 2, "播放页开着时两个首页都不响应")
        self.assertIn("onBack == nil ? immersive.on : immersive.listOn", feed, "首页和点进去的视频各记各的沉浸")

    def test_host_only_two_fingers(self):
        host = HOST.read_text(encoding="utf-8")
        self.assertIn("minimumNumberOfTouches = 2", host)
        self.assertIn("maximumNumberOfTouches = 2", host)
        self.assertIn("cancelsTouchesInView = false", host, "不能吞单指的点按")
        self.assertRegex(host, r"shouldRecognizeSimultaneouslyWith[^\n]*true", "和其他手势同时识别，不抢单指")

    def test_first_launch_guide(self):
        guide = GUIDE.read_text(encoding="utf-8")
        # 只弹一次：记在本机，关掉时写入
        self.assertIn('shownKey = "douyin_gesture_guide_v1"', guide)
        self.assertIn("@AppStorage(DYGestureGuide.shownKey)", guide)
        self.assertRegex(guide, r"func dismiss\(\) \{\s*shown = true", "关掉说明时要记下已看过")
        # 四条说明都在：上滑 / 下滑 / 左右滑 / 捏合铺满
        for t in ("双指上滑", "双指下滑", "双指左右滑", "双指捏合", "铺满全屏"):
            self.assertIn(t, guide)
        feed = FEED.read_text(encoding="utf-8")
        self.assertEqual(feed.count(".dyGestureGuide(eligible:"), 2, "两个首页都要挂首次说明")
        # 左右滑文案按各自界面的顺序写
        self.assertIn("channels: DYTab.allCases.map(\\.title)", feed)
        self.assertIn("channels: DYClassicChannelDrag.order.map(\\.title)", feed)


if __name__ == "__main__":
    unittest.main()
