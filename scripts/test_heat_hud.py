#!/usr/bin/env python3
"""发热监控浮窗：设置里能开关、采样项齐全、不挡手势、不顶高刷新率、日志节流。不联网、不编译。"""
from pathlib import Path
import sys

R = Path(__file__).resolve().parents[1] / "DouDuo"
hud = (R / "DDHeatMonitor.swift").read_text()
app = (R / "DouDuoApp.swift").read_text()
settings = (R / "DYSettingsScreen.swift").read_text()
stream = (R / "DYStreamCache.swift").read_text()
fails = 0


def check(ok, msg):
    global fails
    print(("PASS " if ok else "FAIL ") + msg)
    fails += 0 if ok else 1


check('static let key = "douduo_heat_hud_v1"' in hud, "开关键")
check("DDHeatMonitor" not in settings and "发热监控" not in settings, "设置里不露发热浮窗开关")
check("UserDefaults.standard.removeObject(forKey: DDHeatMonitor.key)" in app, "存过的开启状态启动时清掉，只认启动参数")
check(".onChange(of: heatHUD) { _, _ in DDHeatHUD.sync() }" in app, "开关即时生效")
check("getrusage(RUSAGE_SELF" in hud, "CPU：本进程累计时间")
check("TASK_POWER_INFO_V2" in hud and "task_gpu_utilisation" in hud, "GPU：本进程 GPU 时间")
check("info.task_energy" in hud and "#if targetEnvironment(simulator)" in hud, "功耗：真机读能耗")
check("ProcessInfo.processInfo.thermalState" in hud, "发热档位")
check("DYStreamStore.shared.sessionBytes" in hud, "视频下载速率")
check("ifi_ibytes" in hud, "整机网卡速率")
check("var liveConnections: Int" in stream, "视频连接数")
check("CAFrameRateRange(minimum: 10, maximum: 10, preferred: 10)" in hud, "浮窗自己不顶高刷新率")
check("override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }" in hud, "点击穿透")
check("logCountdown = 5" in hud and "DDHEAT cpu=" in hud, "日志每 5 秒一行")
feed = (R / "DouyinFeedView.swift").read_text()
check("DYStreamStore.shared.register(cur, remote: u)" in feed, "当前条也走边下边播，下载跟播放进度")
cap = (R / "DDFrameRateCap.swift").read_text()
paging = (R / "DYPagingSpeed.swift").read_text()
check(paging.count("DDFrameRateCap.apply(to: next)") == 2, "两处翻页动画都受省电帧率控制")
check("maximum: 60" in cap, "省电帧率上限 60")
check("DDFrameRateCap.key) private var cap60 = false" in settings, "省电帧率默认关")
for f in ("DDFirstFrameWatch.swift", "DYSwipeProbe.swift", "ShortVideoPlayer.swift"):
    check("DDFrameRateCap.probe" in (R / f).read_text(), f"{f} 探针不拉高刷新率")
watch = (R / "DDFirstFrameWatch.swift").read_text()
player = (R / "ShortVideoPlayer.swift").read_text()
rescue = watch[watch.index("private func rescueFrozen"):watch.index("fileprivate func tick()")]
check("rescueFrozen(c, item: item, ms: ms)" in watch, "画面层停在旧帧时会救画面")
check("timeControlStatus == .playing" in rescue and "minBuffered" in rescue and "unfreezeStep < 2" in rescue,
      "只在真在播、数据够时救，且最多两步")
check("again && !ffRebuilt" in player and "ffRebuilt = true; rebuild(exact: true)" in player, "画面卡住一条只重建一次")
sys.exit(1 if fails else 0)
