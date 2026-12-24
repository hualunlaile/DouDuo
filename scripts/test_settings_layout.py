#!/usr/bin/env python3
"""设置页：GuoDuo 同款图标行；精简后的条目位置与默认值。"""
import re, sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
s = (R / "DYSettingsScreen.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

kit = (pathlib.Path(__file__).resolve().parent.parent / "DouDuo/TVKit/DTVSupport.swift").read_text()
check("struct DTVSettingRow" in kit and "RoundedRectangle(cornerRadius: 7, style: .continuous)" in kit, "图标行与 GuoDuo 同款")
check('Toggle("黑边填充", isOn: $letterboxBlur)' in s and "DYVideoAmbient" not in s, "黑边填充只有一个开关（封面模糊 / 纯黑）")
home = s[s.index("struct DYSettingsScreen"):s.index("private struct DDSettingsPage")]
for g in ("capsule", "playback", "danmaku", "feed", "messages", "tv", "help"):
    check(f'"settings.group.{g}"' in home, f"设置首页有分类入口：{g}")
check("Toggle(" not in home, "设置首页不放开关，细项都在二级页")
check("if danmakuEnabled {" in s and "DDFoldChevron" not in s, "弹幕细项在二级页，开着弹幕才显示")
for gone in ("DYNativeSwitchScreen()", "DYDiagnosticsExport", 'Text("调试")', 'Text("诊断")'):
    check(gone not in s, f"设置页已去掉：{gone}")
for gone in ("刷新推荐", "不再推荐看过的视频", "Wi-Fi 省流量", "蜂窝数据省流量", "预缓存数量", "网页版 / 登录",
             "通知里显示会话名称", "onOpenWeb", "onRefresh", "DYSettingInfo"):
    check(gone not in s, f"已去掉：{gone}")
for gone in ("10 秒内重复弹幕去重", "用网页评论框发送", "点回复时自动弹出键盘",
             "边看边缓存", "清空看过记录", "高级设置", "private var advanced"):
    check(gone not in s, f"已去掉：{gone}")
check('"按关键词屏蔽视频"' in s and 'Toggle("离开应用时自动画中画"' in s, "关键词屏蔽、自动画中画还在设置里")
check('@AppStorage("douyin_wide_landscape_v1") var landscapeWhenWide = false' in feed, "横屏只放横屏可开，默认关")
check('@AppStorage("douyin_portrait_mix_v1") var portraitMix = false' in feed, "70% 竖屏可开，默认关")
life = (R / "DYFeedLifecycle.swift").read_text()
check(".onChange(of: feed.portraitMix) { _, _ in host.remixUpcoming() }" in life and feed.count(".modifier(DYFeedLifecycle(") == 2, "切换即重排（两套界面共用 DYFeedLifecycle）")
for back in ('Toggle("横屏时只放横屏内容"', 'Toggle("竖屏时固定 70% 竖屏视频"', 'Toggle("应用内私信通知"'):
    check(back in s, f"加回：{back}")
sys.exit(1 if fails else 0)
