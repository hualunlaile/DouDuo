#!/usr/bin/env python3
"""直播飘屏弹幕（带昵称、视频弹幕同区域）+ 概念模式博主名上方「弹」发弹幕入口。不联网、不编译。"""
from pathlib import Path
import sys
R = Path(__file__).resolve().parents[1] / "DouDuo"
dv = (R / "DYLiveDanmakuView.swift").read_text()
room = (R / "DouyinLiveRoom.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
fails = 0
def check(ok, msg):
    global fails
    print(("PASS " if ok else "FAIL ") + msg); fails += 0 if ok else 1
check('out.append(NSAttributedString(string: e.user + "："' in dv and "if showsName, !e.user.isEmpty" in dv, "飘屏弹幕前面带昵称")
check("let top = max(0, topInset) + 100" in dv and "size.height / 3" in dv, "飘屏区域与视频弹幕一致")
check('Toggle("飘屏弹幕", systemImage: "captions.bubble", isOn: $floatDanmaku)' in room, "直播间「更多」里能切")
check("isCurrent && model.entered && !isLandscape && floatDanmaku" in room, "竖屏打开后顶部飘")
check("DYLiveChatOverlay(messages: floatDanmaku ? [] : messages" in room, "飘屏时左下评论列不再重复显示")
check('Text("弹")' in feed and "danmakuEntryOn && item.images.isEmpty && bridge != nil" in feed and feed.count("DYDanmakuEntryButton(foreground: fg)") == 2, "所有模式博主名上方有「弹」，设置可关")
check("if showsDanmakuEntry { danmakuEntry(fg) }" in feed, "「弹」排在博主名上面一排")
sys.exit(1 if fails else 0)
