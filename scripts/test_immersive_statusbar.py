"""沉浸模式隐藏状态栏（时间 / 信号）：根视图按 DDStatusBarPolicy.hidden 藏，两种首页宿主都要上报沉浸状态。"""
import pathlib, re
root = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
app = (root / "DouDuoApp.swift").read_text()
feed = (root / "DouyinFeedView.swift").read_text()
assert ".statusBarHidden(statusBar.hidden)" in app, "根视图要按合并后的 hidden 藏状态栏"
m = re.search(r"final class DDStatusBarPolicy: ObservableObject \{(.*?)\n\}", app, re.S)
assert m, "缺 DDStatusBarPolicy"
assert "@Published var immersive = false" in m.group(1)
assert re.search(r"var hidden: Bool \{ liveRoom \|\| immersive \|\| concept \}", m.group(1)), "直播间、沉浸、概念模式任一开着都要藏"
assert ".onChange(of: statusBarHidden, initial: true) { _, on in DDStatusBarPolicy.shared.immersive = on }" in feed, "上游首页要上报沉浸（概念模式只在 Duo 外屏藏）"
assert ".onChange(of: statusBarImmersive, initial: true) { _, on in DDStatusBarPolicy.shared.immersive = on }" in feed, "经典首页要上报沉浸"
assert feed.count("DDStatusBarPolicy.shared.immersive = false") == 2, "两种宿主消失时都要复位"
m = re.search(r"private var statusBarImmersive: Bool \{(.*?)\n    \}", feed, re.S)
assert m and "cleanScreen" in m.group(1) and "DYImmersiveState.shared.on" in m.group(1) and "mainTab == .home" in m.group(1), \
    "经典首页：底栏沉浸按钮和更多菜单沉浸都算，只在首页"
print("ok immersive status bar")

# 推荐流刷到直播卡也保持沉浸：沉浸判断不再排除直播卡
assert "current?.live != nil)" not in re.search(r"private var immersiveOn: Bool \{(.*?)\n    \}", feed, re.S).group(1), "上游首页：直播卡不能退出沉浸"
assert "current?.live" not in re.search(r"private var statusBarImmersive: Bool \{(.*?)\n    \}", feed, re.S).group(1), "经典首页：直播卡不能退出沉浸"
live = (root / "DYFeedLivePage.swift").read_text()
assert "private var immersed: Bool { menuImmersive || cleanScreen }" in live, "直播卡要认两种沉浸"
assert ".opacity(immersed ? 0 : 1)" in live and ".allowsHitTesting(!immersed)" in live, "沉浸时直播卡的入口和信息要藏"
m = re.search(r"private var railEntry: \[DYFeedRailEntry\] \{(.*?)\n    \}", live, re.S)
assert m and "if menuImmersive" in m.group(1) and "immersiveColumn" in m.group(1), "侧栏模式沉浸时只留退出键"
assert "if menuImmersive, rootRailTab == nil" in live, "没有侧栏时直播卡自己放退出键"
assert "hidesWhilePlaying: false" in live, "直播卡没有暂停态，退出键要一直显示"
dock = (root / "DYNavigationDock.swift").read_text()
assert "DYHiddenWhilePlaying(enabled: hidesWhilePlaying)" in dock
print("ok immersive on feed live card")

# 沉浸只在播放时藏界面：暂停后菜单回来，「更多」位仍是退出沉浸
assert "!DYPlaybackVisibility.shared.paused" in re.search(r"private var immersiveOn: Bool \{(.*?)\n    \}", feed, re.S).group(1), "上游首页暂停时要退出隐藏"
assert "!DYPlaybackVisibility.shared.paused" in re.search(r"private var statusBarImmersive: Bool \{(.*?)\n    \}", feed, re.S).group(1), "经典首页暂停时状态栏要回来"
assert "private var chromeHidden: Bool { immersed && !DYPlaybackVisibility.shared.paused }" in feed
assert ".environment(\\.duoCleanScreen, immersed)" in feed, "播放器干净画面仍按沉浸开关，暂停不重绑画中画音频"
m = re.search(r"DYRailCapsule\(slots: railSlots\(fg\).*?\n(.*?)moreMenu\(fg\)", feed, re.S)
assert m and ".opacity(chromeHidden ? 0 : 1)" in m.group(1) and "if immersed {" in m.group(1) and "DYImmersiveExitButton" in m.group(1), \
    "侧栏按 chromeHidden 显示，「更多」位按 immersed 换成退出沉浸"
assert "info(fg).opacity(chromeHidden ? 0 : 1)" in feed and "if !chromeHidden, !chromeMode.hidesInfo" in feed
print("ok immersive only while playing")

# 直播卡沉浸：「点击进入直播间」不藏，只藏左下信息；退出键按视频页按钮列占位，落在「更多」位
body = re.search(r"VStack\(spacing: 14\) \{(.*?)\.padding\(\.bottom, tiktokBar \? DYTikTokBar\.bottom\(insets\.bottom\) : max\(insets\.bottom, 12\) \+ 28\)", live, re.S).group(1)
enter_at, info_at = body.index("enterButton"), body.index('"@" + live.owner')
fade_at = body.index(".opacity(immersed ? 0 : 1)")
assert enter_at < info_at < fade_at, "淡出只挂在左下信息上"
assert body.count(".opacity(immersed ? 0 : 1)") == 1
col = re.search(r"private var immersiveColumn: some View \{(.*?)\n    \}", live, re.S).group(1)
assert "DYRailCapsule(slots: slots)" in col and ".hidden()" in col and "exitImmersiveButton" in col, "按钮列占位不显示，下面放退出键"
assert col.count("DYRailSlot(") == 5 and "immersive.share" in col and "rootRailTab == nil" in col, "占位按钮个数要跟视频页一致（无侧栏时多一个搜索）"
assert "DYDuoMetrics.actionRailHorizontalOffset(" in live and "vSize == .compact ? 8 : 56" in live, "无侧栏时照视频页按钮列定位"
print("ok live card keeps enter button, exit aligned")
