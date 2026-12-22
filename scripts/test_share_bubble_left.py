#!/usr/bin/env python3
"""胶囊靠左时转发对话框长在分享键右边，不能跑出屏幕。"""
from pathlib import Path
root = Path(__file__).resolve().parents[1] / "DouDuo"
for name in ("DouyinMessages.swift", "DYConceptChrome.swift"):
    s = (root / name).read_text()
    assert "let onLeft = a.midX < geo.size.width / 2" in s, name
    assert "tailOnLeading: onLeft" in s, name + "：尖角要朝着分享键"
msg = (root / "DouyinMessages.swift").read_text()
assert "onLeft ? geo.size.width - a.maxX : a.minX" in msg, "宽度按分享键那一侧剩下的地方算"
print("ok share bubble left")
