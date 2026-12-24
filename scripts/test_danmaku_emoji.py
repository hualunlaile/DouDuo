#!/usr/bin/env python3
"""视频弹幕的官方表情：[名称] 拆分规则（真编译跑）+ 引擎重画、输入条、按需加载的接线。不联网。"""
from pathlib import Path
import subprocess, sys, tempfile
R = Path(__file__).resolve().parents[1] / "DouDuo"
engine = (R / "DYDanmakuEngine.swift").read_text(encoding="utf-8")
box = (R / "DYDanmakuInput.swift").read_text(encoding="utf-8")
fails = 0
def check(ok, msg):
    global fails
    print(("PASS " if ok else "FAIL ") + msg); fails += 0 if ok else 1

START, END = "// MARK: - danmaku-emoji-text\n", "// MARK: - danmaku-emoji-text-end"
pure = engine[engine.index(START):engine.index(END)]
MAIN = r'''
let known: Set<String> = ["[微笑]", "[比心]"]
func t(_ s: String, _ want: [DYDanmakuEmojiText.Piece]) {
    let got = DYDanmakuEmojiText.split(s) { known.contains($0) }
    precondition(got == want, "\\(s) -> \\(got)")
}
t("你好", [.text("你好")])
t("好[微笑]的", [.text("好"), .emoji("[微笑]"), .text("的")])
t("[微笑][微笑][比心]", [.emoji("[微笑]"), .emoji("[微笑]"), .emoji("[比心]")])
t("[没有这个]哈", [.text("[没有这个]哈")])
t("[[微笑]", [.text("["), .emoji("[微笑]")])
t("[微笑", [.text("[微笑")])
t("]微笑[", [.text("]微笑[")])
t("[这是一段很长很长很长很长的方括号内容]", [.text("[这是一段很长很长很长很长的方括号内容]")])
t("😀[比心]", [.text("😀"), .emoji("[比心]")])
t("", [])
precondition(DYDanmakuEmojiText.mayContain("a[b]") && !DYDanmakuEmojiText.mayContain("]a[") && !DYDanmakuEmojiText.mayContain("普通"))
print("ok")
'''
with tempfile.TemporaryDirectory() as d:
    (Path(d) / "lib.swift").write_text("import Foundation\n" + pure, encoding="utf-8")
    (Path(d) / "main.swift").write_text(MAIN, encoding="utf-8")
    b = subprocess.run(["swiftc", f"{d}/lib.swift", f"{d}/main.swift", "-o", f"{d}/t"], capture_output=True, text=True)
    r = subprocess.run([f"{d}/t"], capture_output=True, text=True) if b.returncode == 0 else b
    check(r.returncode == 0 and r.stdout.strip() == "ok", "表情代码拆分规则 " + r.stderr[-400:])

check("DYEmojiStore.shared.$names" in engine and "DYEmojiStore.shared.$images" not in engine, "整套到齐才重画一次，不跟着每张图重画")
adopt = engine[engine.index("private func adoptEmojis()"):engine.index("required init?")]
check("mayContain(d.text)" in adopt and "removeFromSuperlayer" not in adopt, "只重画带表情代码的，在飞的不动")
check("alpha: opacity" in engine, "表情跟随弹幕透明度")
check("mayContain($0.text)" in box and box.count("DYEmojiStore.shared.load") == 1, "弹幕里有表情代码才加载")
check("if on { model.showEmoji = false }" in box and "if !showInput, showEmoji { showEmoji = false }" in box, "键盘弹出 / 收起输入条时面板收起")
check("DYLiveEmojiPanel(identifier:" in box, "表情面板与直播间共用")
sys.exit(1 if fails else 0)
