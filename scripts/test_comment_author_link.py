# 评论区头像 / 昵称跳转作者主页的静态检查：确认接线完整、匿名与待发送评论不会被包成可点的入口。
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parent.parent
src = (root / "DouDuo" / "DouyinFeedView.swift").read_text(encoding="utf-8")

failures = []


def check(name, ok):
    if ok:
        print("PASS", name)
    else:
        failures.append(name)
        print("FAIL", name)


check("环境键 dyOpenCommentAuthor 已声明",
      re.search(r"@Entry var dyOpenCommentAuthor: \(\(DYAweme\.Author\) -> Void\)\? = nil", src) is not None)

injections = re.findall(r"\.environment\(\\\.dyOpenCommentAuthor, \{ a in showComments = false; authorTarget = a \}\)", src)
check("两个 feed 页都注入了作者主页回调（共 2 处）", len(injections) == 2)

check("评论面板读取该环境键",
      re.search(r"@Environment\(\\\.dyOpenCommentAuthor\) private var openCommentAuthor", src) is not None)

m = re.search(r"private func authorLink<Label: View>\(.*?\n    \}\n", src, re.S)
helper = m.group(0) if m else ""
check("authorLink 辅助方法存在", bool(helper))
check("authorLink 要求 sec_uid 非空", "let sec = c.sec, !sec.isEmpty" in helper)
check("authorLink 排除本地待发送评论", "!DYPendingSend.isLocal(c.id)" in helper)
check("authorLink 无可跳转时原样输出 label", "} else {\n            label()" in helper)

row = re.search(r"private func rowBody\(_ c: DYComment\) -> some View \{.*?\n    \}\n", src, re.S)
row = row.group(0) if row else ""
check("头像经 authorLink 包裹", "authorLink(c) {\n                CachedAsyncImage" in row)
check("昵称经 authorLink 包裹", "authorLink(c) { Text(c.name)" in row)

check("没有新增开关（不引入新的 AppStorage 键）",
      not re.search(r"@AppStorage\([^)]*(comment|avatar|author)[^)]*\)", src, re.I))

# 列表播放器（我的作品、作者作品、搜索、历史、消息里打开的视频）也要接上，否则点头像没反应
ext = (root / "DouDuo" / "DouyinExtras.swift").read_text(encoding="utf-8")
lp = re.search(r"struct DYListPlayer: View \{.*?\n\}\n", ext, re.S)
lp = lp.group(0) if lp else ""
check("列表播放器注入了评论作者回调", ".environment(\\.dyOpenCommentAuthor" in lp)
check("列表播放器先收评论再开主页", "showComments = false" in lp and "openAuthor(a)" in lp)

if failures:
    print(f"{len(failures)} 项检查失败")
    sys.exit(1)
print("全部通过")
