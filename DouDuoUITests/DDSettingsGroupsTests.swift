import XCTest

/// 「更多 → 壁纸广场」和设置的分类二级页
final class DDSettingsGroupsTests: XCTestCase {
    private func shot(_ app: XCUIApplication, _ n: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a)
    }

    private func launch(_ mode: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DOUDUO_CHROME_MODE"] = mode
        app.launchEnvironment["OD_NOTICE_OFF"] = "1"
        app.launchEnvironment["DOUDUO_HASHTAG_FIXTURE"] = "1"
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO", "-douduo_dismissed_update_v1", "9.9.9", "-duoduomain_tab_v1", "首页"]
        app.launch()
        let news = app.buttons["whatsnew.close"].firstMatch
        if news.waitForExistence(timeout: 8) { news.tap(); _ = news.waitForNonExistence(timeout: 5) }
        for _ in 0..<3 {
            let ok = app.buttons["知道了"].firstMatch
            guard ok.waitForExistence(timeout: 4) else { break }
            ok.tap(); sleep(1)
        }
        return app
    }

    private func openMore(_ app: XCUIApplication) {
        let q = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["douyin.more", "douyin.concept.more"]))
        XCTAssertTrue(q.firstMatch.waitForExistence(timeout: 30)); sleep(1)
        (q.allElementsBoundByIndex.first { $0.isHittable } ?? q.firstMatch)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func plazaFromMore(_ mode: String) {
        let app = launch(mode)
        openMore(app)
        let plaza = app.buttons["douyin.plaza"].firstMatch
        XCTAssertTrue(plaza.waitForExistence(timeout: 8), "\(mode)「更多」里没有壁纸广场")
        sleep(1); shot(app, "more-\(mode)")
        XCTAssertTrue(plaza.isHittable); plaza.tap()
        XCTAssertTrue(app.navigationBars["壁纸广场"].waitForExistence(timeout: 8), "\(mode) 没打开壁纸广场")
        sleep(2); shot(app, "plaza-\(mode)")
        app.buttons["dtv.plaza.done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["壁纸广场"].waitForNonExistence(timeout: 5))
        app.terminate()
    }

    /// 概念模式：「电视」只在连过电视后出现，「壁纸广场」一直都在。要 iOS 27.1 以上，低版本没有概念界面
    private func tvInMore(_ mode: String, tv: Bool) {
        let app = XCUIApplication()
        app.launchEnvironment = ["DOUDUO_CHROME_MODE": mode, "DOUDUO_TV_FIXTURE": tv ? "1" : "0"]
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO"]
        app.launch()
        defer { app.terminate() }
        let more = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["douyin.more", "douyin.concept.more"])).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30), "\(mode) 没有更多按钮")
        more.tap()
        XCTAssertTrue(app.buttons["douyin.plaza"].firstMatch.waitForExistence(timeout: 8), "\(mode) tv=\(tv) 没有壁纸广场")
        XCTAssertEqual(app.buttons["douyin.tvnow"].firstMatch.exists, tv, "\(mode) tv=\(tv)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "more-\(mode)-\(tv)"; shot.lifetime = .keepAlways; add(shot)
    }
    func testTVInMoreConcept() throws {
        guard #available(iOS 27.1, *) else { throw XCTSkip("概念界面要 iOS 27.1") }
        tvInMore("conceptRail", tv: false); tvInMore("conceptRail", tv: true)
    }

    func testPlazaFromMoreClassic() { plazaFromMore("duoClassic") }
    func testPlazaFromMoreConcept() { plazaFromMore("conceptRail") }

    func testSettingsGroups() {
        let app = launch("conceptRail")
        openMore(app)
        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8)); settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8)); sleep(2)
        shot(app, "settings-home")
        for (id, title) in [("capsule", "胶囊与状态栏"), ("playback", "播放与清晰度"), ("danmaku", "弹幕与手势"), ("feed", "推荐内容"),
                            ("messages", "私信与续火花"), ("tv", "电视与壁纸"), ("help", "反馈与通知")] {
            let row = app.buttons["settings.group.\(id)"].firstMatch
            for _ in 0..<5 where !(row.exists && row.isHittable) { app.swipeUp() }
            XCTAssertTrue(row.exists, "没有分类 \(title)"); row.tap()
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 5), "没打开 \(title)"); sleep(1); shot(app, "group-\(id)")
            // Duo 的系统返回键在右侧时间下面，不在标题栏第一个；按标识找，找不到就按位置点
            let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label IN %@", ["返回", "Back"])).firstMatch
            if back.exists { back.tap() } else { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.895, dy: 0.292)).tap() }
            XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5), "\(title) 退不回设置")
        }
        shot(app, "settings-home-bottom")
        // 二级页的「完成」要一次关掉整个设置
        app.buttons["settings.group.help"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["反馈与通知"].waitForExistence(timeout: 5))
        app.navigationBars["反馈与通知"].buttons["settings.done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["反馈与通知"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["设置"].exists, "完成只退了一层")
    }
}
