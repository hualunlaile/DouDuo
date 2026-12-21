#!/usr/bin/env python3
"""空推荐被锁在离线态时，重试和回到前台必须退出锁再拉，不能直接调用 loadMore。"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST = (ROOT / "DouDuo/DYRecommendFeedHost.swift").read_text()
FEED = (ROOT / "DouDuo/DouyinFeedView.swift").read_text()
APP = (ROOT / "DouDuo/DouDuoApp.swift").read_text()
OFF = (ROOT / "DouDuo/DYOfflineDownloads.swift").read_text()

assert "func retryEmptyRecommendations(" in HOST
assert "func recoverStuckEmptyFeed()" in HOST
assert "feed.offlinePlayback = false" in HOST[HOST.index("func retryEmptyRecommendations"):HOST.index("func recoverStuckEmptyFeed")]
assert "await feed.loadMore(bridge)" in HOST[HOST.index("func retryEmptyRecommendations"):HOST.index("func recoverStuckEmptyFeed")]
# 在线且没有离线视频可播时，走重试而不是空的 resumeOnlineRecommendations
online = HOST[HOST.index("if !offline {"):HOST.index("await resumeOnlineRecommendations()")]
assert "feed.items.isEmpty" in online and "retryEmptyRecommendations(recheckPath: false)" in online

assert FEED.count('Button("重试") { Task { await retryEmptyRecommendations() } }') == 2
assert 'Button("重试") { Task { await feed.loadMore(bridge)' not in FEED
LIFE = (ROOT / "DouDuo/DYFeedLifecycle.swift").read_text()
# 两套界面共用 DYFeedLifecycle：网络恢复补拉只写一份，两套都挂上
assert LIFE.count("DYOfflineDownloads.shared.$reachabilityTick") == 1
assert FEED.count(".modifier(DYFeedLifecycle(") == 2
assert "func reloadIfStalled()" in FEED
assert "DDPAGE wait-timeout" in FEED
assert "guard !offlinePlayback else { return }" in FEED  # 有离线视频时仍不打网络

assert "DYOfflineDownloads.shared.recheck()" in APP
assert "func recheck()" in OFF
assert "reachabilityTick" in OFF
assert "startMonitor()" in OFF
print("ok")
