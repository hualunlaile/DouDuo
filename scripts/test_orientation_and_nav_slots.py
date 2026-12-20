#!/usr/bin/env python3
"""「更多」里的屏幕方向锁 + 概念导航胶囊自定义三格：接线检查。"""
import pathlib, re, unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
APP = (ROOT / "DouDuo" / "DouDuoApp.swift").read_text()
LAND = (ROOT / "DouDuo" / "DYLiveLandscape.swift").read_text()
FEED = (ROOT / "DouDuo" / "DouyinFeedView.swift").read_text()
CHROME = (ROOT / "DouDuo" / "DYConceptChrome.swift").read_text()
SETTINGS = (ROOT / "DouDuo" / "DYSettingsScreen.swift").read_text()


class OrientationLock(unittest.TestCase):
    def test_app_delegate_honours_lock_after_live_room(self):
        live = APP.index("DYLiveOrientation.lock")
        mine = APP.index("DYOrientationLock.current.mask")
        self.assertLess(live, mine, "直播间的方向锁要排在「更多」的锁前面")

    def test_live_room_exit_returns_to_user_lock(self):
        self.assertIn("mask ?? DYOrientationLock.current.mask ?? DYOrientationLock.systemDefault", LAND)

    def test_toggle_landscape_lock(self):
        # 只有「自动」和「锁横屏」两档：竖屏时点一下锁横屏，解锁回系统自动
        self.assertIn("case auto, landscape", LAND)
        self.assertIn("var next: Self { self == .auto ? .landscape : .auto }", LAND)
        # 先让系统重新问支持方向，再请求旋转
        a = LAND.index("static func apply()")
        body = LAND[a:a + 600]
        self.assertLess(body.index("setNeedsUpdateOfSupportedInterfaceOrientations"), body.index("requestGeometryUpdate"))

    def test_landscape_lock_has_escape_when_nav_hidden(self):
        # 概念模式横屏会收起导航胶囊，锁横屏时必须留解锁按钮
        i = FEED.index("private var conceptNavDock")
        block = FEED[i:i + 900]
        self.assertIn("DYOrientationLock.landscape.rawValue", block)
        self.assertIn("DYOrientationLock.set(.auto)", block)
        # 解锁按钮常驻，不随播放淡出（横屏播放时也要点得到）
        self.assertNotIn("DYHiddenWhilePlaying", block[:block.index("douyin.orientation.unlock")])

    def test_unlock_follows_physical_orientation(self):
        self.assertIn("current.mask ?? physicalMask ?? systemDefault", LAND)

    def test_every_more_menu_has_it(self):
        # 所有「更多」都是概念同款对话框：概念 / 经典共用一份格子，概念视频页一份，默认 / 简洁 / 极简一份
        self.assertEqual(FEED.count("id: DYOrientationLock.moreIdentifier"), 3)
        self.assertEqual(FEED.count("DYOrientationLockMenu()"), 0)


class NavSlots(unittest.TestCase):
    def test_recommend_and_more_fixed(self):
        i = CHROME.index("if showsChannels {")
        block = CHROME[i:i + 700]
        self.assertIn('Entry(id: "recommend"', block)
        self.assertIn("slotIDs.compactMap(slotEntry)", block)
        self.assertIn("out.append(moreEntry)", block)
        self.assertLess(block.index('"recommend"'), block.index("slotIDs"))

    def test_defaults_search_replaces_live(self):
        self.assertIn('static let defaults = ["douyin.concept.search", "messages", "mine"]', CHROME)

    def test_options_match_panel_items(self):
        opts = re.findall(r'Option\(id: ("[^"]+"|[A-Za-z.]+), title', CHROME)
        ids = {o.strip('"') for o in opts}
        for builtin in ("live", "messages", "mine"):
            self.assertIn(builtin, ids)
        for lit in re.findall(r'DYConceptMoreItem\(id: "([^"]+)"', FEED[FEED.index("conceptRailMoreItems: [DYConceptMoreItem]"):][:4000]):
            self.assertIn(lit, ids, f"更多面板里的 {lit} 没进可选图标")
        self.assertNotIn("recommend", ids)

    def test_replaced_builtins_stay_reachable(self):
        i = CHROME.index("private var panelItems")
        block = CHROME[i:i + 1400]
        for k in ('"live"', '"messages"', '"mine"'):
            self.assertIn(f"!used.contains({k})", block)
        self.assertIn("ForEach(panelItems)", CHROME)

    def test_swap_not_duplicate(self):
        self.assertIn("if let j = s.firstIndex(of: id), j != i { s[j] = s[i] }", CHROME)

    def test_settings_entry(self):
        self.assertIn("DYConceptNavSlotsScreen()", SETTINGS)
        i = SETTINGS.index("DYConceptNavSlotsScreen()")
        self.assertLess(SETTINGS.index("if DDChromeMode.isConceptRail(chromeMode) {"), i)
        self.assertLess(i, SETTINGS.index('header: { Text("胶囊") }'))


if __name__ == "__main__":
    unittest.main()
