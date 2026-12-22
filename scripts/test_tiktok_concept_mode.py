#!/usr/bin/env python3
"""TikTok 概念版：概念那一套（导航胶囊 / 信息页 / 居中画面）全都要，点赞 / 评论 / 收藏 / 转发横排到作者文案下面，右侧没有按钮列。不联网、不编译。"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
FEED = (ROOT / "DouDuo" / "DouyinFeedView.swift").read_text()
SETTINGS = (ROOT / "DouDuo" / "DYSettingsScreen.swift").read_text()
PLAYER = (ROOT / "DouDuo" / "ShortVideoPlayer.swift").read_text()
MSG = (ROOT / "DouDuo" / "DouyinMessages.swift").read_text()


class TikTokConceptMode(unittest.TestCase):
    def test_mode_registered_and_named(self):
        self.assertRegex(FEED, r"case classic, rail, minimal, duoClassic, concept, conceptRail, conceptTikTok\n")
        self.assertIn('case .conceptTikTok: "TikTok 概念版"', FEED)

    def test_shares_concept_shell(self):
        self.assertIn("var isConceptRail: Bool { self == .conceptRail || self == .conceptTikTok }", FEED)
        self.assertIn("var usesRail: Bool { self == .rail || self == .minimal || isConceptRail }", FEED)
        # 首页外壳不能再写死只认 conceptRail，否则 TikTok 版没有导航胶囊
        self.assertNotIn("chromeMode == .conceptRail", FEED)
        self.assertIn("DDChromeMode.isConceptRail(chromeModeRaw)", MSG)
        self.assertIn('chromeModeRaw == "conceptTikTok"', PLAYER, "左右滑快进 / 进度在胶囊上")

    def test_bottom_bar_replaces_right_column(self):
        self.assertIn("guard isCurrent, onBack == nil, !chromeMode.bottomActions, let rootRailTab else { return [] }", FEED)
        self.assertIn("if !chromeMode.bottomActions { conceptColumn(fg) }", FEED)
        self.assertIn("infoAndActions(fg).transition(.opacity)", FEED)
        bar = FEED[FEED.index("private func bottomActionBar"):][:2400]
        order = [bar.index(f'"douyin.{k}"') for k in ("like", "comments", "collect", "share")]
        self.assertEqual(order, sorted(order), "横排顺序：点赞 评论 收藏 转发")
        self.assertIn("shareAnchor = $0", bar, "转发对话框尖角对准底部那颗转发键")
        self.assertIn("likeWithHUD", bar)
        self.assertIn("collectWithHUD", bar)

    def test_tiktok_metrics(self):
        # 照 TikTok：四格等宽内容靠左、数字在图标右、宽图标按心形宽度缩
        self.assertIn(".frame(maxWidth: .infinity, alignment: .leading)", FEED[FEED.index("struct DYTikTokBarButton"):][:1800])
        self.assertIn("enum DYTikTokBar", FEED)
        self.assertIn('case "ellipsis.bubble.fill": min(121.0 / 132, 108.0 / 120)', FEED)
        self.assertIn("if !chromeMode.bottomActions { Spacer(minLength: 0) }", FEED, "按钮排撑满到导航胶囊左边")

    def test_live_bar_and_caption(self):
        live = (ROOT / "DouDuo" / "DYFeedLivePage.swift").read_text()
        title = (ROOT / "DouDuo" / "DouyinExpandableTitle.swift").read_text()
        # 推荐流直播：按钮排在标题下，右侧不出列
        self.assertIn("if chromeModeRaw == DDChromeMode.conceptTikTok.rawValue { return [] }", live)
        self.assertIn("if tiktokBar { tiktokActions", live)
        # 日期行缩小、展开紧跟标题、不放音乐行
        # 所有模式的标题统一：日期行缩小、「展开」紧跟标题、不放音乐行
        self.assertEqual(FEED.count(".font(.system(size: DYTikTokBar.metadata))"), 2)
        self.assertEqual(FEED.count("inlineToggle: true"), 2)
        self.assertNotIn("DYClassicExpandableTitle(", FEED)
        self.assertNotIn('systemImage: "music.note"', FEED)
        self.assertIn("if canExpand, !expanded { toggleButton }", title)
        # 标题宽度随屏幕自适应（Duo 内屏 / 横屏不缩成一小截）
        self.assertIn(".frame(maxWidth: Self.inlineMaxWidth(container: containerWidth), alignment: .leading)", title)
        self.assertIn("min(container, max(minInlineWidth, container * 0.62))", title)

    def test_capsule_progress_width(self):
        ring = (ROOT / 'DouDuo' / 'DYConceptChrome.swift').read_text().split('final class DYRainbowCapsuleView: UIView')[1]
        self.assertIn('progressScale: CGFloat = 1.5', ring)
        self.assertIn('progressScale = 1', ring.split('func setStyle(')[1].split('}')[0])
        self.assertIn('lineMask, progressWidth)', ring)
        self.assertIn('track.lineWidth = lineWidth', ring)
        self.assertIn('glowMask, lineWidth * 3.5', ring)

    def test_settings_groups(self):
        settings = (ROOT / 'DouDuo' / 'DYSettingsScreen.swift').read_text()
        group = settings.split('if DDChromeMode.isConceptRail(chromeMode) {', 1)[1].split('header: { Text("胶囊") }')[0]
        self.assertIn('settings.navTint', group)
        self.assertIn('settings.navSlots', group)
        duo = group.split('if DYDuoMetrics.isDuoHardware, !capsuleLeft {')[1]
        for key in ('settings.duoAlignInner', 'settings.duoAlignOuter'):
            self.assertIn(key, duo)
        self.assertLess(settings.index('douyin.danmaku.opacity'), settings.index('settings.danmakuEntry'))
        self.assertIn('header: { Text("弹幕") }', settings)

    def test_nav_tint_setting(self):
        tint = (ROOT / "DouDuo" / "DYNavTint.swift").read_text()
        chrome = (ROOT / "DouDuo" / "DYConceptChrome.swift").read_text()
        settings = (ROOT / "DouDuo" / "DYSettingsScreen.swift").read_text()
        for case in ("black", "clear", "rainbow", "white", "red", "blue", "custom"):
            self.assertIn(case, tint)
        self.assertIn("ColorPicker(", tint)
        # 透明和上面按钮胶囊同一种毛玻璃；黑色描边，防止黑画面上看不出胶囊
        self.assertIn("            content.ddMediaGlassCapsule()", tint)
        self.assertNotIn("glassEffect(.clear", tint)
        self.assertIn("if outline { Capsule().strokeBorder(", tint)
        self.assertIn(".modifier(DYNavTintGlass())", chrome)
        self.assertNotIn(".glassEffect(.regular.tint(Color.black.opacity(DYConceptMetrics.navTint)), in: .capsule)", chrome)
        self.assertIn("DYNavTintScreen()", settings)
        self.assertIn('"settings.navTint"', settings)

    def test_settings_nav_slots_for_both(self):
        i = SETTINGS.index("DYConceptNavSlotsScreen()")
        self.assertLess(SETTINGS.index("if DDChromeMode.isConceptRail(chromeMode) {"), i)
        self.assertLess(i, SETTINGS.index('header: { Text("胶囊") }'))


if __name__ == "__main__":
    unittest.main()
