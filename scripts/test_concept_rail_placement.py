#!/usr/bin/env python3
"""概念模式右缘按钮列：任意胶囊大小都不进系统状态列、不出屏、不压导航胶囊。编译生产代码真跑。"""
import pathlib, subprocess, tempfile

root = pathlib.Path(__file__).resolve().parents[1]
src = (root / "DouDuo/DYConceptChrome.swift").read_text()


def cut(start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


assert "static let range: ClosedRange<Double> = 0.85...1.3" in src, "胶囊大小上限"
metrics = cut("enum DYConceptMetrics {", "extension EnvironmentValues {")
layout = cut("struct DYConceptRailLayout: Equatable {", "/// 在按钮列自己的位置读尺寸")
feed = (root / "DouDuo/DouyinFeedView.swift").read_text()
column = feed[feed.index("    private func conceptColumn("):feed.index("    private func railSlots(")]
assert "DYConceptRailLayoutReader { l in" in column, "按钮列要在自己的位置读尺寸，否则缩不动"
placement = cut("struct DYConceptRailPlacement: Equatable {", "    /// 右缘那一条里系统状态列") + "}\n"
code = """import Foundation
enum DYRailCapsule { static let width: CGFloat = 44 }
enum DYCapsuleSize { nonisolated(unsafe) static var scale: CGFloat = 1 }
""" + metrics + layout + placement + """
@main struct T {
    static func main() {
        for h in [CGFloat(669), 678, 852, 956] {
            for step in 17...26 {
                DYCapsuleSize.scale = CGFloat(step) / 20
                let status = h * 0.3, full = DYConceptRailLayout.at(0, avatar: false)
                // 单独视频页：返回键、返回键 + 退出沉浸
                for extra in [CGFloat(56), 112] {
                    let p = DYConceptRailPlacement.make(height: h, statusBottom: status, extra: extra, floor: 34)
                    precondition(h - p.bottom - p.layout.height - extra >= status + 7.9, "进状态列 h=\\(h) s=\\(step)")
                    precondition(p.bottom >= 34, "出屏")
                    precondition(p.layout == full, "单独视频页不该缩图标 h=\\(h) s=\\(step)")
                }
                // 首页：下面有导航胶囊
                let nav = DYConceptMetrics.railBottom(items: 5)
                let home = DYConceptRailPlacement.make(height: h, statusBottom: status, extra: 0, floor: nav)
                precondition(home.bottom >= nav, "压住导航胶囊")
                precondition(h - home.bottom - home.layout.height >= status + 7.9, "首页进状态列 h=\\(h) s=\\(step)")
                // 没有状态列：保持居中
                let free = DYConceptRailPlacement.make(height: h, statusBottom: 0, extra: 56, floor: 34)
                precondition(abs(free.bottom - (h - free.layout.height) / 2) < 0.1, "没有状态列时应居中")
            }
        }
        // 矮屏：再挤也不出屏、不压导航胶囊
        DYCapsuleSize.scale = 1.3
        let short = DYConceptRailPlacement.make(height: 440, statusBottom: 132, extra: 112, floor: 34)
        precondition(short.bottom >= 34 && 440 - short.bottom - short.layout.height - 112 >= 0, "矮屏出屏")
        print("PASS concept rail placement")
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    f = pathlib.Path(tmp) / "t.swift"
    f.write_text(code)
    subprocess.run(["swiftc", "-parse-as-library", str(f), "-o", tmp + "/t"], check=True)
    subprocess.run([tmp + "/t"], check=True)
