#!/usr/bin/env python3
"""新版默认：概念界面 + 封面模糊只切一次并提示可在设置里换；直板机横屏收起概念导航胶囊。"""
import pathlib, sys
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
feed = (R / "DouyinFeedView.swift").read_text()
app = (R / "DouDuoApp.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

nd = feed[feed.index("enum DDNewDefaults {"):]
nd = nd[:nd.index("\n}\n") + 3]
check("guard !d.bool(forKey: appliedKey) else { return }" in nd and "d.set(true, forKey: appliedKey)" in nd, "只切一次，之后用户改回去不再动")
check("DDChromeMode.availableCases.contains(.conceptRail)" in nd and "DDChromeMode.conceptRail.rawValue, forKey: DDChromeMode.key" in nd, "默认切到概念（系统不支持时不切）")
check("d.set(true, forKey: DYLetterboxFill.key)" in nd, "黑边默认封面模糊")
check("设置 → 界面里切换" in nd, "提示里说明可以在设置里换")
check(app.index("DDNewDefaults.apply()") > app.index("DDChromeMode.migrateRetiredModes()"), "启动时在读取模式前套新默认")
check("DDNewDefaults.announce(shared.feed)" in feed, "首页出来后提示一次")
dock = feed[feed.index("    private var hidesConceptNavForLandscape: Bool {"):feed.index("    /// 概念简洁：信息 / 我的页右下角也是这根导航胶囊")]
check("return hingeClosed && (vSize == .compact || feedHost.width > feedHost.height)" in dock and "return vSize == .compact" in dock, "直板机横屏、Duo 外屏横放都收起导航胶囊")
_land = dock[dock.index("if hidesConceptNavForLandscape {"):dock.index("} else if #available(iOS 27.1, *) {", dock.index("if hidesConceptNavForLandscape {"))]
check("DYConceptNavCapsule" not in _land and "DYOrientationLock.landscape.rawValue" in _land, "横屏时不画黑色导航胶囊（只在锁横屏时留一颗解锁按钮）")
rail = feed[feed.index("    private func conceptTopRail("):feed.index("    private var hidesConceptNavForLandscape: Bool {")]
check("let navHidden = hidesConceptNavForLandscape" in rail and "DYConceptRailLayout.fitting(h - 24" in rail, "胶囊收起时按钮列按整屏高度取尺寸")
check("navHidden ? max(12, (h - layout.height) / 2)" in rail, "胶囊收起时按钮列上下居中")
chrome = (R / "DYConceptChrome.swift").read_text()
settings = (R / "DYSettingsScreen.swift").read_text()
live = (R / "DYFeedLivePage.swift").read_text()
cap = (R / "DYRailCapsule.swift").read_text()
check('Toggle("按钮胶囊", isOn: $conceptRailGlass)' in settings and "if chromeMode == DDChromeMode.conceptRail.rawValue {" in settings, "设置里有按钮胶囊开关（概念模式下显示）")
check("if glass { content.ddMediaGlassCapsule() } else { content.themeShadow(.mediaLabel) }" in chrome, "关掉只留图标（带阴影）")
col = feed[feed.index("    private func conceptColumn("):]
col = col[:col.index(".modifier(DYHoldBoostArea")]
check(".ddConceptRailBackground()" in col and ".ddMediaGlassCapsule()" not in col, "视频按钮列跟开关走")
check(".ddConceptRailBackground()" in live, "直播频道按钮列跟开关走")
check("DYRailCapsule(slots: liveChannelSlots, concept: true)" in feed and "if concept { content.ddConceptRailBackground() }" in cap, "直播列表按钮列跟开关走，其它模式不变")
duo = (R / "DouyinDuoLayout.swift").read_text()
check("let centered = DDChromeMode.isConceptRail(chromeModeRaw)" in duo and "raisesFit && !centered ?" in duo, "概念模式完整画面上下居中，跟按钮列对齐")
sys.exit(1 if fails else 0)
