import XCTest

/// 设置里的「电视桌面」「壁纸广场」。要给环境变量才跑：
/// `TEST_RUNNER_DTV_ADB_SILENT` / `TEST_RUNNER_DTV_ADB_NEVER`（假电视 ip:端口）、`TEST_RUNNER_DTV_PLAZA_BASE` / `_KEY` / `_FACE`（本机广场后台、头像地址）。
final class DTVDesktopTests: XCTestCase {
    private func shot(_ app: XCUIApplication, _ n: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a)
    }

    private func open(_ id: String, env: [String: String] = [:], online: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        for (k, v) in env { app.launchEnvironment[k] = v }
        app.launchEnvironment["DOUDUO_CHROME_MODE"] = "duoClassic"
        app.launchEnvironment["OD_NOTICE_OFF"] = "1"      // 公告和手势说明都有「知道了」，叠在一起会点错
        if !online { app.launchEnvironment["DOUDUO_HASHTAG_FIXTURE"] = "1" }     // 这个开关会禁掉抖音接口
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO", "-douduo_dismissed_update_v1", "9.9.9", "-duoduomain_tab_v1", "首页"]
        app.launch()
        let news = app.buttons["whatsnew.close"].firstMatch
        if news.waitForExistence(timeout: 8) { news.tap(); _ = news.waitForNonExistence(timeout: 5) }
        // 新装后还有公告和手势说明盖着首页，逐个关掉
        for _ in 0..<3 {
            let ok = app.buttons["知道了"].firstMatch
            guard ok.waitForExistence(timeout: 4) else { break }
            ok.tap(); sleep(1)
        }
        let more = app.buttons["douyin.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30)); sleep(1)
        (app.buttons.matching(identifier: "douyin.more").allElementsBoundByIndex.first { $0.isHittable } ?? more)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8)); settings.tap()
        let group = app.buttons["settings.group.tv"].firstMatch
        for _ in 0..<6 where !(group.exists && group.isHittable) { app.swipeUp() }
        XCTAssertTrue(group.waitForExistence(timeout: 5)); group.tap()
        let link = app.buttons[id].firstMatch
        for _ in 0..<10 where !(link.exists && link.isHittable) { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 5), "设置里没有入口 \(id)"); link.tap()
        return app
    }

    private func type(_ app: XCUIApplication, _ id: String, _ text: String) {
        let f = app.textFields[id]
        for _ in 0..<4 where !(f.exists && f.isHittable) { app.swipeUp() }
        XCTAssertTrue(f.waitForExistence(timeout: 8)); f.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { f.tap(); _ = app.keyboards.firstMatch.waitForExistence(timeout: 3) }
        f.typeText(text)
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func admin(_ base: String, _ key: String, _ path: String, _ body: [String: String]? = nil) throws -> [String: Any] {
        var r = URLRequest(url: URL(string: base + "/api/tvwall-admin/" + path)!)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if let body { r.httpMethod = "POST"; r.httpBody = try JSONSerialization.data(withJSONObject: body) }
        var out: Data?
        let done = expectation(description: path)
        URLSession.shared.dataTask(with: r) { d, _, _ in out = d; done.fulfill() }.resume()
        wait(for: [done], timeout: 20)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(out)) as? [String: Any])
    }

    /// 点了允许但原连接不回应的电视：要能自己往下走；一直不点的电视：能取消、能返回
    func testApproval() throws {
        let e = ProcessInfo.processInfo.environment
        guard let silent = e["DTV_ADB_SILENT"], let never = e["DTV_ADB_NEVER"] else { throw XCTSkip("没给假电视") }
        let app = open("settings.tvDesktop")
        type(app, "dtv.desk.ip", never); app.buttons["dtv.desk.connect"].tap()
        let ask = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "请看电视屏幕")).firstMatch
        XCTAssertTrue(ask.waitForExistence(timeout: 15), "没提示去电视上点允许")
        XCTAssertTrue(app.navigationBars["电视桌面"].buttons.firstMatch.isHittable, "等授权时没有返回按钮"); shot(app, "approval-waiting")
        let cancel = app.buttons["dtv.desk.cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 3)); cancel.tap()
        XCTAssertTrue(app.textFields["dtv.desk.ip"].waitForExistence(timeout: 5), "取消后没回到选电视"); shot(app, "approval-cancelled")
        let f = app.textFields["dtv.desk.ip"]
        for _ in 0..<4 where !f.isHittable { app.swipeUp() }
        f.tap()
        if let old = f.value as? String, old == never { f.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count)) }
        f.typeText(silent); app.buttons["dtv.desk.connect"].tap()
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        XCTAssertTrue(ask.waitForNonExistence(timeout: 20), "点了允许还卡着")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "FAKE TV")).firstMatch.waitForExistence(timeout: 10)); shot(app, "approval-passed")
    }

    /// 连两台电视：选哪台就传到哪台，转发面板也要先问。给 `DTV_AERIAL_A` / `_B`（假桌面地址，IP 不同）才跑；实际落在哪台由外面的脚本看假桌面的记录
    func testTwoTVs() throws {
        let e = ProcessInfo.processInfo.environment
        guard let a = e["DTV_AERIAL_A"], let b = e["DTV_AERIAL_B"], let ha = URL(string: a)?.host, let hb = URL(string: b)?.host else { throw XCTSkip("没给假桌面") }
        var app = open("settings.tvWallpaper")
        let off = app.buttons["断开这台电视"].firstMatch
        for _ in 0..<6 {      // 清掉上次留下的连接
            if app.textFields["dtv.wall.address"].waitForExistence(timeout: 3) { break }
            for _ in 0..<6 where !(off.exists && off.isHittable) { app.swipeUp() }
            off.tap(); sleep(1)
        }
        type(app, "dtv.wall.address", a); app.buttons["dtv.wall.connect"].tap()
        let rowA = app.buttons["dtv.wall.tv.\(ha)"].firstMatch, rowB = app.buttons["dtv.wall.tv.\(hb)"].firstMatch
        XCTAssertTrue(rowA.waitForExistence(timeout: 10), "第一台没连上")
        sleep(3)      // 等连接页换成壁纸页、键盘收完
        app.buttons["dtv.wall.addtv"].firstMatch.tap()
        let manual = app.buttons["手动输入地址"].firstMatch
        XCTAssertTrue(manual.waitForExistence(timeout: 5)); manual.tap()
        let f = app.alerts.textFields.firstMatch
        XCTAssertTrue(f.waitForExistence(timeout: 5)); f.tap(); f.typeText(b)
        app.alerts.buttons["连接"].tap()
        XCTAssertTrue(rowB.waitForExistence(timeout: 10), "第二台没连上"); XCTAssertTrue(rowA.exists, "连第二台把第一台挤掉了")
        XCTAssertTrue(app.staticTexts["自带 \(hb)"].firstMatch.waitForExistence(timeout: 8)); shot(app, "two-b")

        for (row, host) in [(rowA, ha), (rowB, hb)] {
            for _ in 0..<4 where !row.isHittable { app.swipeDown() }
            row.tap(); sleep(2)
            app.buttons["dtv.wall.pick"].firstMatch.tap()
            let cells = app.images.matching(NSPredicate(format: "identifier == %@", "PXGGridLayout-Info"))
            XCTAssertTrue(cells.firstMatch.waitForExistence(timeout: 20)); sleep(1)
            cells.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let add = app.buttons.matching(NSPredicate(format: "label IN %@", ["Add", "添加", "完成", "Done"])).firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 5)); add.tap()
            let note = any(app, "dtv.wall.note")
            XCTAssertTrue(note.waitForExistence(timeout: 40), "没提示传好"); XCTAssertTrue(note.label.contains(host), note.label)
            shot(app, "two-sent-\(host)")
        }
        app.terminate()

        // 最近用的是 B；转发面板里选 A
        app = XCUIApplication()
        app.launchEnvironment = ["DOUDUO_SHARE_LAYOUT": "1", "DOUDUO_FORWARD_LAYOUT_FIXTURE": "1", "DOUDUO_MESSAGE_FIXTURE": "1", "DOUDUO_CHROME_MODE": "conceptTikTok", "DOUDUO_SHARE_WORK": "7722668681683315641"]
        app.launch()
        XCTAssertTrue(app.buttons["douyin.share"].waitForExistence(timeout: 15)); app.buttons["douyin.share"].tap()
        let wall = app.buttons["douyin.forward.action.tvwallpaper"]
        XCTAssertTrue(wall.waitForExistence(timeout: 10)); sleep(1); wall.tap()
        let pick = app.alerts.buttons.matching(NSPredicate(format: "label CONTAINS %@", ha)).firstMatch
        XCTAssertTrue(pick.waitForExistence(timeout: 5), "两台电视没有先问"); shot(app, "two-forward"); pick.tap()
        sleep(45); shot(app, "two-forward-done")
    }

    /// 默认匿名；选了账号，后台和广场都要看到昵称、头像
    func testPlazaSign() throws {
        let e = ProcessInfo.processInfo.environment
        guard let base = e["DTV_PLAZA_BASE"], let key = e["DTV_PLAZA_KEY"], let face = e["DTV_PLAZA_FACE"], base.contains("127.0.0.1") else { throw XCTSkip("没给本机广场后台") }
        let env = ["DTV_PLAZA_BASE": base, "DTV_PLAZA_SIGN": "测试昵称", "DTV_PLAZA_FACE": face]
        let tag = String(Int(Date().timeIntervalSince1970) % 100_000)
        var app = open("settings.tvPlaza", env: env)
        for name in ["匿\(tag)", "名\(tag)"] {
            XCTAssertTrue(app.buttons["dtv.plaza.add"].firstMatch.waitForExistence(timeout: 15)); app.buttons["dtv.plaza.add"].firstMatch.tap()
            XCTAssertTrue(app.buttons["dtv.plaza.upload"].waitForExistence(timeout: 5)); app.buttons["dtv.plaza.upload"].tap()
            let pick = app.buttons["dtv.plaza.pick"].firstMatch
            XCTAssertTrue(pick.waitForExistence(timeout: 5)); pick.tap()
            let cells = app.images.matching(NSPredicate(format: "identifier == %@", "PXGGridLayout-Info"))
            XCTAssertTrue(cells.firstMatch.waitForExistence(timeout: 20)); sleep(1)
            cells.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "×")).firstMatch.waitForExistence(timeout: 60))
            type(app, "dtv.plaza.name", name + "\n")
            let sign = any(app, "dtv.plaza.sign")
            for _ in 0..<4 where !(sign.exists && sign.isHittable) { app.swipeUp() }
            if name.hasPrefix("名") {
                sign.tap()
                let me = app.buttons["抖音 · 测试昵称"].firstMatch
                XCTAssertTrue(me.waitForExistence(timeout: 5), "没有账号可选"); shot(app, "sign-menu"); me.tap(); sleep(1)
            }
            shot(app, "sign-\(name.prefix(1))")
            let own = app.switches["dtv.plaza.own"].firstMatch
            for _ in 0..<4 where !(own.exists && own.isHittable) { app.swipeUp() }
            own.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            app.buttons["dtv.plaza.submit"].tap()
            let ok = any(app, "dtv.plaza.submitted").waitForExistence(timeout: 60)
            XCTAssertTrue(ok, any(app, "dtv.plaza.uperror").exists ? any(app, "dtv.plaza.uperror").label : "没提交成功")
            app.buttons["完成"].firstMatch.tap(); sleep(1)
        }
        let rows = try XCTUnwrap(try admin(base, key, "list?status=pending")["items"] as? [[String: Any]]).filter { ($0["name"] as? String)?.hasSuffix(tag) == true }
        XCTAssertEqual(rows.count, 2)
        for r in rows {
            let signed = (r["name"] as? String)?.hasPrefix("名") == true
            XCTAssertEqual(r["author"] as? String, signed ? "测试昵称" : ""); XCTAssertEqual(r["author_from"] as? String, signed ? "douyin" : "")
            XCTAssertEqual((r["avatar"] as? String ?? "").isEmpty, !signed, "头像不对")
            XCTAssertEqual(try admin(base, key, "approve", ["id": XCTUnwrap(r["id"] as? String)])["ok"] as? Bool, true)
        }
        app.terminate()
        app = open("settings.tvPlaza", env: env)
        let cell = app.staticTexts["名\(tag)"].firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 15)); sleep(2); shot(app, "sign-list"); cell.tap()
        let by = any(app, "dtv.plaza.by")
        XCTAssertTrue(by.waitForExistence(timeout: 10)); XCTAssertTrue(by.label.contains("测试昵称") && by.label.contains("抖音"), by.label); sleep(2); shot(app, "sign-detail")
    }

    /// 横竖筛选：本机广场里要先有「横图样张」「竖图样张」各一张
    func testPlazaShape() throws {
        guard let base = ProcessInfo.processInfo.environment["DTV_PLAZA_BASE"], base.contains("127.0.0.1") else { throw XCTSkip("没给本机广场后台") }
        continueAfterFailure = false
        let app = open("settings.tvPlaza", env: ["DTV_PLAZA_BASE": base])
        defer { app.terminate() }
        let wide = app.staticTexts["横图样张"].firstMatch, tall = app.staticTexts["竖图样张"].firstMatch
        XCTAssertTrue(wide.waitForExistence(timeout: 20)); XCTAssertTrue(tall.waitForExistence(timeout: 5)); sleep(2); shot(app, "shape-all")
        app.buttons["dtv.plaza.more"].firstMatch.tap()
        app.buttons["横屏"].firstMatch.tap()
        XCTAssertTrue(tall.waitForNonExistence(timeout: 10), "横屏里还有竖图"); XCTAssertTrue(wide.waitForExistence(timeout: 10)); sleep(1); shot(app, "shape-wide")
        app.buttons["dtv.plaza.more"].firstMatch.tap()
        app.buttons["竖屏"].firstMatch.tap()
        XCTAssertTrue(wide.waitForNonExistence(timeout: 10), "竖屏里还有横图"); XCTAssertTrue(tall.waitForExistence(timeout: 10)); sleep(2); shot(app, "shape-tall")
        tall.tap(); sleep(3); shot(app, "shape-detail")
        let save = app.buttons["dtv.plaza.save"].firstMatch
        for _ in 0..<5 where !(save.exists && save.isHittable) { app.swipeUp() }
        XCTAssertTrue(save.exists, "没有下载到手机"); save.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons.matching(NSPredicate(format: "label IN %@", ["允许", "好", "Allow", "OK", "允许添加照片"])).firstMatch
        if allow.waitForExistence(timeout: 6) { allow.tap() }
        let note = any(app, "dtv.plaza.note")
        // 提示在按钮下面，屏幕矮时要滚下去才有
        for _ in 0..<4 where !note.waitForExistence(timeout: 4) { app.swipeUp() }
        let ok = note.exists; shot(app, "shape-saved")
        XCTAssertTrue(ok, any(app, "dtv.plaza.senderror").exists ? any(app, "dtv.plaza.senderror").label : "没存成功")
        XCTAssertTrue(note.label.contains("已存到手机相册"), note.label)
    }

    /// 从转发面板发到本机广场：匿名、抖音名各一条，后台只有链接；广场里封面标题由手机取
    func testPlazaForward() throws {
        let e = ProcessInfo.processInfo.environment
        guard let base = e["DTV_PLAZA_BASE"], let key = e["DTV_PLAZA_KEY"], base.contains("127.0.0.1") else { throw XCTSkip("没给本机广场后台") }
        for (work, button) in [("7722668681683315641", "匿名发布"), ("7702287364219079972", "用抖音名「测试昵称」发布")] {
            let app = XCUIApplication()
            app.launchEnvironment = ["DOUDUO_SHARE_LAYOUT": "1", "DOUDUO_FORWARD_LAYOUT_FIXTURE": "1", "DOUDUO_MESSAGE_FIXTURE": "1", "DOUDUO_CHROME_MODE": "conceptTikTok",
                                     "DOUDUO_TV_FIXTURE": "1", "DOUDUO_SHARE_WORK": work, "DTV_PLAZA_BASE": base, "DTV_PLAZA_SIGN": "测试昵称"]
            app.launch()
            XCTAssertTrue(app.buttons["douyin.share"].waitForExistence(timeout: 15)); app.buttons["douyin.share"].tap()
            let plaza = app.buttons["douyin.forward.action.tvplaza"]
            XCTAssertTrue(plaza.waitForExistence(timeout: 10)); sleep(1); plaza.tap()
            XCTAssertTrue(app.alerts.buttons[button].waitForExistence(timeout: 5)); app.alerts.buttons[button].tap()
            sleep(4); shot(app, "forward-\(work)"); app.terminate()
            let rows = try XCTUnwrap(try admin(base, key, "list?status=live")["items"] as? [[String: Any]])
            let r = try XCTUnwrap(rows.first { ($0["link"] as? String)?.hasSuffix(work) == true }, "广场里没有 \(work)")
            XCTAssertEqual(r["author"] as? String, button == "匿名发布" ? "" : "测试昵称")
            XCTAssertEqual(r["w"] as? Int, 0)
        }
        let app = open("settings.tvPlaza", env: ["DTV_PLAZA_BASE": base])
        let cell = app.buttons["dtv.plaza.item"].firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 15)); sleep(8); shot(app, "forward-list")
        XCTAssertFalse(app.staticTexts["抖音视频"].exists, "标题没取到")
        cell.tap()
        XCTAssertTrue(any(app, "dtv.plaza.player").waitForExistence(timeout: 20)); sleep(3); shot(app, "forward-detail")
        let report = app.buttons["dtv.plaza.report"]
        for _ in 0..<5 where !(report.exists && report.isHittable) { app.swipeUp() }
        XCTAssertTrue(any(app, "dtv.plaza.rights").label.contains("版权归原作者所有")); shot(app, "rights")
        report.tap()
        let copyright = app.buttons["侵犯版权或肖像"].firstMatch
        XCTAssertTrue(copyright.waitForExistence(timeout: 5)); XCTAssertTrue(app.buttons["违规、广告或其他"].firstMatch.exists); sleep(1); shot(app, "report")
        copyright.tap()
        XCTAssertTrue(any(app, "dtv.plaza.note").waitForExistence(timeout: 10), "举报没成功"); shot(app, "reported")
        let pending = try XCTUnwrap(try admin(base, key, "list?status=pending")["items"] as? [[String: Any]])
        XCTAssertTrue(pending.contains { ($0["reason"] as? String)?.contains("侵权") == true }, "侵权举报没有立刻隐藏")
    }

    /// 抖音作品的出处：列表和详情有原作者，能复制原链接，能在 App 里打开原视频。只读线上广场，不写入
    func testPlazaSource() throws {
        guard ProcessInfo.processInfo.environment["DTV_PLAZA_SOURCE"] == "1" else { throw XCTSkip("要联网，给了 DTV_PLAZA_SOURCE 才跑") }
        let app = open("settings.tvPlaza", online: true)
        let tab = app.buttons["抖音"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["dtv.plaza.item"].firstMatch.waitForExistence(timeout: 15)); sleep(3)     // 等页面停稳再点，免得点到封面上
        shot(app, "source-before"); print("DTVTAB", tab.frame, app.buttons.matching(NSPredicate(format: "label == '抖音'")).count)
        tab.tap(); sleep(1)
        XCTAssertFalse(any(app, "dtv.plaza.origin").exists, "点分类却打开了详情")
        XCTAssertTrue(tab.isSelected, "没切到抖音分类")
        let cell = app.buttons["dtv.plaza.item"].firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 15)); sleep(8); shot(app, "source-list")
        XCTAssertTrue(cell.label.contains("@"), "列表没有原作者：\(cell.label)")
        cell.tap()
        XCTAssertTrue(any(app, "dtv.plaza.player").waitForExistence(timeout: 20))
        let watch = app.buttons["dtv.plaza.watch"].firstMatch
        for _ in 0..<5 where !(watch.exists && watch.isHittable) { app.swipeUp() }
        XCTAssertTrue(any(app, "dtv.plaza.origin").label.contains("@"), any(app, "dtv.plaza.origin").label)
        let copy = app.buttons["dtv.plaza.copy"].firstMatch
        copy.tap(); sleep(1); XCTAssertTrue(copy.label.contains("已复制"), copy.label); shot(app, "source-detail")
        watch.tap(); sleep(12); shot(app, "source-watch")
        XCTAssertFalse(app.alerts.firstMatch.exists, app.alerts.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " "))
        XCTAssertFalse(watch.isHittable, "没有打开播放器")
    }

    /// 「下载到手机」：拒绝权限有提示；允许后图片、视频进相册；下载中能取消。相册里的文件由外面的脚本逐字节核对
    func testPlazaSave() throws {
        guard let base = ProcessInfo.processInfo.environment["DTV_PLAZA_BASE"], base.contains("127.0.0.1") else { throw XCTSkip("没给本机广场后台") }
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let env = ["DTV_PLAZA_BASE": base]
        XCUIApplication().resetAuthorizationStatus(for: .photos)
        var app = open("settings.tvPlaza", env: env)
        func enter(_ name: String) {
            let t = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            XCTAssertTrue(app.buttons["dtv.plaza.add"].firstMatch.waitForExistence(timeout: 15)); sleep(1)
            for _ in 0..<5 where !(t.exists && t.isHittable) { app.swipeUp() }
            XCTAssertTrue(t.waitForExistence(timeout: 5), "列表里没有 \(name)"); t.tap()
            let b = app.buttons["dtv.plaza.save"]
            XCTAssertTrue(b.waitForExistence(timeout: 10))
            for _ in 0..<4 where !b.isHittable { app.swipeUp() }
            b.tap()
        }
        func answer(_ names: [String]) {
            for n in names { let b = board.buttons[n].firstMatch; if b.waitForExistence(timeout: 4) { b.tap(); return } }
            XCTFail("没弹相册权限")
        }
        func close() { app.buttons["关闭"].firstMatch.tap(); sleep(1) }
        enter("测试图片"); answer(["Don’t Allow", "Don't Allow", "不允许"])
        let err = any(app, "dtv.plaza.senderror")
        XCTAssertTrue(err.waitForExistence(timeout: 8)); XCTAssertTrue(err.label.contains("相册权限"), err.label); shot(app, "save-denied")
        app.terminate(); XCUIApplication().resetAuthorizationStatus(for: .photos)
        app = open("settings.tvPlaza", env: env)
        var first = true
        for n in ["测试图片", "测试视频", "测试外壳"] {
            enter(n); if first { answer(["Allow", "允许", "好", "OK"]); first = false }
            let ok = any(app, "dtv.plaza.note")
            XCTAssertTrue(ok.waitForExistence(timeout: 30), "\(n)：" + (err.exists ? err.label : "没提示存好")); XCTAssertEqual(ok.label, "已存到手机相册"); shot(app, "save-\(n)"); close()
        }
        enter("测试大片")
        let stop = app.buttons["dtv.plaza.savecancel"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8)); sleep(2); shot(app, "save-progress")
        XCTAssertFalse(app.buttons["dtv.plaza.save"].isEnabled); stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 8), "取消不掉"); sleep(1)
        XCTAssertFalse(any(app, "dtv.plaza.note").exists); XCTAssertFalse(err.exists, err.exists ? err.label : ""); XCTAssertTrue(app.buttons["dtv.plaza.save"].isEnabled); shot(app, "save-cancelled"); close()
        guard let dy = ProcessInfo.processInfo.environment["DTV_PLAZA_DOUYIN"] else { return }
        enter(dy)
        let ok = any(app, "dtv.plaza.note")
        XCTAssertTrue(ok.waitForExistence(timeout: 90), "抖音：" + (err.exists ? err.label : "没提示存好")); shot(app, "save-douyin")
    }
}
