#!/usr/bin/env python3
"""关于页内容从官网拉：过滤规则 + 坏数据兜底 + 设置页已接上。

Run: python3 scripts/test_about_remote.py -v
不联网：编 ODDouyinAccount.swift 里的纯数据部分，喂几份 JSON 看结果。
"""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = next(p for p in (ROOT / "DouDuo/ODDouyinAccount.swift", ROOT / "HongGuo/UI/ODDouyinAccount.swift") if p.exists())
APP = "douduo" if "DouDuo" in str(SRC) else "guoduo"
SETTINGS = ROOT / ("DouDuo/DYSettingsScreen.swift" if APP == "douduo" else "HongGuo/UI/HGUpdateViews.swift")

MAIN = r'''
import Foundation
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL " + name); exit(1) } }
func decode(_ s: String) -> ODAboutContent? { try? JSONDecoder().decode(ODAboutContent.self, from: Data(s.utf8)) }
let B = ODAboutContent.builtin
// 内置那份：抖多里不列抖多、果多里不列果多，果多 TV 两边都列
let dd = B.sections(for: "douduo"), gd = B.sections(for: "guoduo")
check(dd.map(\.id) == ["family"] && gd.map(\.id) == ["family"], "内置只有其他 App，不带抖音号")
check(!dd[0].items.contains { $0.id == "douduo" } && dd[0].items.contains { $0.id == "guoduo" }, "抖多不列自己")
check(!gd[0].items.contains { $0.id == "guoduo" } && gd[0].items.contains { $0.id == "douduo" }, "果多不列自己")
check(gd[0].items.contains { $0.id == "guoduo-tv" }, "果多里列果多 TV")
// 去掉抖音：删掉 follow 组 → 只剩 family
let noDY = decode(#"{"schema":1,"sections":[{"id":"family","title":"我们的其他 App","items":[{"id":"x","kind":"app","title":"新 App","icon":"https://oneduo.app/about/x.png","url":"https://oneduo.app/x"}]}]}"#)!
check(noDY.sections(for: "douduo").map(\.id) == ["family"], "后台删掉抖音组就不显示")
check(noDY.sections(for: "douduo")[0].items[0].title == "新 App", "后台加的新 App 显示出来")
// only / hide
let scoped = decode(#"{"sections":[{"id":"a","only":["guoduo"],"items":[{"id":"l","kind":"link","title":"只给果多","url":"https://a.b"}]},{"id":"b","items":[{"id":"m","kind":"link","title":"不给抖多","url":"https://a.b","hide":["douduo"]},{"id":"n","kind":"link","title":"都给","url":"https://a.b"}]}]}"#)!
check(scoped.sections(for: "douduo").map(\.id) == ["b"] && scoped.sections(for: "douduo")[0].items.map(\.id) == ["n"], "only / hide 对抖多")
check(scoped.sections(for: "guoduo").map(\.id) == ["a", "b"] && scoped.sections(for: "guoduo")[1].items.count == 2, "only / hide 对果多")
// 坏数据：不认识的种类、http 链接、抖音卡没 uid → 不显示；组空了整组不显示；多余字段不报错
let bad = decode(#"{"sections":[{"id":"z","extra":1,"items":[{"id":"q","kind":"banner","title":"新种类","url":"https://a.b"},{"id":"r","kind":"link","title":"明文","url":"http://a.b"},{"id":"s","kind":"douyin","title":"没 uid"}]}]}"#)
check(bad != nil, "多余字段不报错")
check(bad!.sections(for: "douduo").isEmpty, "坏行都不显示，空组不显示")
check(decode(#"{"oops":true}"#) == nil, "缺 sections 解析失败（不会覆盖缓存）")
check(ODAboutContent.iconURL("douduo.png")?.absoluteString == "https://oneduo.app/about/douduo.png", "图标相对路径")
check(ODAboutContent.iconURL("https://x.y/i.png")?.absoluteString == "https://x.y/i.png", "图标完整地址")
print("about passed")
'''


def data_part(src: str) -> str:
    """只留数据部分（到 ODAboutStore 之前），不需要 SwiftUI / UIKit。"""
    head = src.split("/// 拉取 + 缓存", 1)[0]
    return head.replace("import SwiftUI\n", "").replace("import UIKit\n", "import Foundation\n")


class AboutRemoteTests(unittest.TestCase):
    def test_logic(self):
        with tempfile.TemporaryDirectory(prefix="about-remote-") as tmp:
            lib = Path(tmp) / "about.swift"
            lib.write_text(data_part(SRC.read_text(encoding="utf-8")))
            main = Path(tmp) / "main.swift"
            main.write_text(MAIN)
            out = Path(tmp) / "about"
            built = subprocess.run(["swiftc", str(lib), str(main), "-o", str(out)], capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr[-1500:])
            run = subprocess.run([str(out)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_settings_uses_remote(self):
        s = SETTINGS.read_text(encoding="utf-8")
        self.assertIn(f'ODAboutSections(app: "{APP}"', s)
        self.assertNotIn("ODFamilyAppsRows", s, "旧的写死清单不该再用")
        self.assertNotIn('Text("关注我们")', s, "分组标题由官网给")

    def test_fetch_rules(self):
        src = SRC.read_text(encoding="utf-8")
        self.assertIn('"https://oneduo.app/about/about.json"', src)
        self.assertRegex(src, r"> 3600", "最多 1 小时拉一次")
        self.assertRegex(src, r"guard !c\.sections\.isEmpty else \{ return \}", "网上空的不覆盖缓存")


if __name__ == "__main__":
    unittest.main()
