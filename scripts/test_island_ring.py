#!/usr/bin/env python3
"""沉浸模式灵动岛彩虹进度圈：直板机套灵动岛、Duo 外屏套前摄；刘海屏不画；设置里能关。不联网、不编译。"""
from pathlib import Path
import sys
R = Path(__file__).resolve().parents[1] / "DouDuo"
ring = (R / "DYIslandRing.swift").read_text()
chrome = (R / "DYConceptChrome.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
player = (R / "ShortVideoPlayer.swift").read_text()
settings = (R / "DYSettingsScreen.swift").read_text()
fails = 0
def check(ok, msg):
    global fails
    print(("PASS " if ok else "FAIL ") + msg); fails += 0 if ok else 1
check("reservedRegions(kind: .occlusion)" in ring and "f.width < 70, f.height < 70" in ring, "Duo 外屏：只认小块挖孔")
check("if DYDuoMetrics.isDuoHardware { return nil }" in ring, "Duo 没挖孔时不猜灵动岛")
check("rect.minY > 4, rect.width > rect.height * 2" in ring, "刘海不算灵动岛")
check("window.convert(rect, from: screen.fixedCoordinateSpace)" in ring, "横屏时转到当前方向")
check("DYRainbowCapsuleView()" in ring and "v.setStyle(width:" in ring, "跟导航胶囊同一种彩虹")
check("if r.width > r.height {" in chrome, "横胶囊路径（灵动岛）")
check("guard islandRing, immersiveOn, !overlayOpen" in feed and "if showsIslandRing {" in feed, "只在播放时画（直播、暂停、盖着别的页面不画）")
check("return DYImmersiveState.shared.on || (chromeMode.isConceptRail && hidesConceptNavForLandscape)" in feed, "沉浸模式，或概念模式横屏收起导航胶囊时画")
check("progressOnRail || DYImmersiveState.shared.on" in player, "沉浸模式下任何界面都推送进度")
check("!currentIsLiveCard else { return false }" in feed and "?.live != nil" in feed, "推荐里刷到直播卡时收起")
check('Toggle("灵动岛进度圈", isOn: $islandRing)' in settings, "设置里能关")
check(".allowsHitTesting(false)" in ring, "不挡手势")
sys.exit(1 if fails else 0)
