#!/usr/bin/env python3
"""冷启动秒开池：省流量下 Wi-Fi 仍整条留几条没看过的短视频。"""
import subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE = (ROOT / "DouDuo/DouyinVideoCache.swift").read_text()


def extract(src, start):
    i = src.index(start)
    depth, j, opened = 0, i, False
    while True:
        c = src[j]
        if c == "{": depth += 1; opened = True
        elif c == "}": depth -= 1
        j += 1
        if opened and depth == 0: return src[i:j]


class LaunchPoolTests(unittest.TestCase):
    def test_wired(self):
        self.assertIn("whole == 0 && !DYNetPath.shared.cellular", CACHE)
        # 秒开池要独立于 job（划动会取消 job），否则一条都补不成
        self.assertIn("poolTask = Task {", CACHE)
        self.assertIn("let plan = (whole == 0 ? [] :", CACHE)
        self.assertIn("poolTask?.cancel(); poolTask = nil", CACHE)

    def test_plan(self):
        fn = extract(CACHE, "    nonisolated static func launchPoolPlan(").replace("nonisolated static func", "func")
        src = r'''
import Foundation
struct DYAweme { let id: String; var duration: Double; var images: [String] = []; var play: String? = "u" }
let launchPoolTarget = 3
let blockingDuration: Double = 90
func localURL(_ id: String) -> URL? { id == "local" ? URL(fileURLWithPath: "/x") : nil }
''' + fn + r'''
func v(_ id: String, _ d: Double) -> DYAweme { DYAweme(id: id, duration: d) }
// 跳过紧挨的下一条；只挑短视频；已在本地的不重复下
var p = launchPoolPlan(ahead: [v("next", 20), v("a", 30), v("long", 600), v("local", 10), v("b", 15), v("c", 40), v("d", 9)], pending: [])
precondition(p == ["a", "b", "c"], "\(p)")
// 已有 2 条没看过：只补 1 条
p = launchPoolPlan(ahead: [v("next", 20), v("a", 30), v("b", 15)], pending: ["x", "y"])
precondition(p == ["a"], "\(p)")
// 池满不下
p = launchPoolPlan(ahead: [v("next", 20), v("a", 30)], pending: ["x", "y", "z"])
precondition(p.isEmpty, "\(p)")
// 图文不下
var g = v("g", 10); g.images = ["i"]
p = launchPoolPlan(ahead: [v("next", 20), g], pending: [])
precondition(p.isEmpty, "\(p)")
print("ok")
'''
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / "main.swift"; f.write_text(src)
            r = subprocess.run(["swiftc", str(f), "-o", str(Path(d) / "t")], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            r = subprocess.run([str(Path(d) / "t")], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)


if __name__ == "__main__":
    unittest.main()
