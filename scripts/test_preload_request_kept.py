#!/usr/bin/env python3
"""预热播放器挂起的请求不能被当成泄漏掐掉：掐掉后播放器不再要数据，划过去播完预热几秒就卡死。"""
from pathlib import Path
root = Path(__file__).resolve().parents[1] / "DouDuo"
cache = (root / "DYStreamCache.swift").read_text()
feed = (root / "DouyinFeedView.swift").read_text()
plan = (root / "DYStreamPlan.swift").read_text()
assert "parks >= 4" not in cache, "不能按 park 次数结束：当前条每 0.25 秒叫醒一次，不到 1 秒就够 4 次"
i = cache.index("req.finishLoading(with: URLError(.cancelled))")
guard = cache[i - 700:i]
assert "isKept(e.id)" in guard and "isCurrent(e.id)" in guard and "idleRequestMax" in guard, "预热池留着的、当前条的都不结束"
assert "idleRequestMax: TimeInterval = 30" in plan
assert "setKept(near.union(ids), owner: ObjectIdentifier(self))" in feed, "预热窗口变了要登记"
assert "setKept(nil, owner: ObjectIdentifier(self))" in feed, "预热池清空要撤掉登记，否则真泄漏的永远不结束"
print("ok preload requests kept")
