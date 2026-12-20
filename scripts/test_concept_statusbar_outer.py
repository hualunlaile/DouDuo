#!/usr/bin/env python3
"""概念模式藏时间 / 信号只针对 Duo 外屏播放时；直板机、Duo 内屏不藏；沉浸模式照旧藏。不联网、不编译。"""
from pathlib import Path
import sys
feed = (Path(__file__).resolve().parents[1] / "DouDuo" / "DouyinFeedView.swift").read_text()
ok = all([
    "guard immersiveOn, DYDuoMetrics.isDuoHardware else { return false }" in feed,
    "return DYImmersiveState.shared.on || hingeClosed" in feed,
    "return (DYDuoMetrics.isDuoHardware && (cleanScreen || menuImmersive)) || conceptPlaying" in feed,
    ".onChange(of: statusBarHidden, initial: true)" in feed,
    "!DYPlaybackVisibility.shared.paused && DYDuoMetrics.isDuoHardware && hingeClosed" in feed,
    "statusBar.concept = raw == DDChromeMode.conceptRail.rawValue" not in (Path(__file__).resolve().parents[1] / "DouDuo" / "DouDuoApp.swift").read_text(),
    feed.count(".onChange(of: coverStatusHidden, initial: true) { _, on in DDStatusBarPolicy.shared.concept = on }") == 2,
    "chromeMode.isConceptRail && DYDuoMetrics.isDuoHardware && hingeClosed && !outerStatusShown && (showMessages || showMine)" in feed,
    "conceptMode && DYDuoMetrics.isDuoHardware && hingeClosed && !outerStatusShown && (showMessages || showMine)" in feed,
    # 设置「外屏显示时间 / 电池」打开时外屏不藏
    "if hingeClosed && outerStatusShown { return false }" in feed,
    "if DYDuoMetrics.isDuoHardware && hingeClosed && outerStatusShown { return false }" in feed,
    "DYDuoMetrics.isDuoHardware && (hingeClosed ? alignOuter : alignInner)" in feed,
    feed.count("DDStatusBarPolicy.shared.concept = false }") == 2,
    "guard tab != .live, !DYPlaybackVisibility.shared.paused else { return false }" in feed,
])
print(("PASS" if ok else "FAIL") + " 概念模式只在 Duo 外屏播放时藏时间；外屏消息 / 我的也藏；直板机沉浸不藏")
sys.exit(0 if ok else 1)
