import XCTest

/// 问题反馈（真提交到 oneduo.app，内容带「测试，请忽略」）：更多 → 设置 → 问题反馈；
/// 机型 / 系统自动填好，带截图 + 视频（>10MB 自动压缩）+ 日志提交，回到「我的反馈」能拉到开发者回写的状态并补充。
/// 开发者那一侧由外面的脚本模拟（FC_FEEDBACK_EXPECT_REPLY=1 时等「暂时没能复现」）。
final class DDFeedbackTests: XCTestCase {
    func testFeedbackFlow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = [
            "DOUDUO_CHROME_MODE": "duoClassic",
            "DOUDUO_HASHTAG_FIXTURE": "1",
            "DOUDUO_APPEARANCE": "system",
            "FC_FEEDBACK_VIDEO": "/tmp/hg-fb-h264.mov",
            "FC_FEEDBACK_IMAGE": "/tmp/hg-fb-shot.png",
            "FC_FEEDBACK_TEXT": "【测试，请忽略】推荐页上下滑到第三条视频时画面卡住，声音还在继续播放。",
        ]
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO",
                               "-douduo_dismissed_update_v1", "9.9.9", "-duoduomain_tab_v1", "首页"]
        addTeardownBlock { app.terminate() }
        app.launch()

        let more = app.buttons.matching(identifier: "douyin.more").allElementsBoundByIndex.first { $0.isHittable }
            ?? app.buttons["douyin.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30))
        more.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()

        let group = app.buttons["settings.group.help"].firstMatch
        for _ in 0..<6 where !(group.exists && group.isHittable) { app.swipeUp() }
        XCTAssertTrue(group.waitForExistence(timeout: 5)); group.tap()
        let entry = app.descendants(matching: .any)["settings.feedback"].firstMatch
        for _ in 0..<6 where !entry.isHittable { app.swipeUp() }
        shot(app, "1-设置入口")
        entry.tap()
        XCTAssertTrue(app.navigationBars["问题反馈"].waitForExistence(timeout: 5))
        let device = app.textFields["fc.feedback.device"]
        XCTAssertTrue(device.waitForExistence(timeout: 5))
        print("FB device=\(device.value ?? "")")

        let done = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "已压缩")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 90), "视频没压完")
        print("FB video=\(done.label)")
        shot(app, "2-压缩完成")
        app.swipeUp()
        let sys = app.textFields["fc.feedback.system"]
        if sys.waitForExistence(timeout: 3) { print("FB system=\(sys.value ?? "")") }
        shot(app, "3-下半屏")

        sleep(3)   // 服务端丢掉打开页面 3 秒内的提交（防机器人）
        let submit = app.buttons["fc.feedback.submit"]
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        let id = app.staticTexts["fc.feedback.doneID"]
        XCTAssertTrue(id.waitForExistence(timeout: 90), "提交没成功")
        print("FB submitted=\(id.label)")
        shot(app, "4-提交成功")
        app.buttons["fc.feedback.openMine"].tap()
        XCTAssertTrue(app.navigationBars["我的反馈"].waitForExistence(timeout: 5))

        guard ProcessInfo.processInfo.environment["FC_FEEDBACK_EXPECT_REPLY"] == "1" else { return }
        XCTAssertTrue(app.staticTexts["暂时没能复现"].waitForExistence(timeout: 60), "没拉到开发者回写的状态")
        shot(app, "5-我的反馈-有新进度")
        app.cells.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["fc.feedback.reply"].waitForExistence(timeout: 5))
        shot(app, "6-反馈详情-回复")
        app.buttons["fc.feedback.supplement"].tap()
        XCTAssertTrue(app.navigationBars["补充说明"].waitForExistence(timeout: 5))
        let tv = app.textViews["fc.feedback.text"]
        tv.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { tv.tap() }
        tv.typeText("测试补充")
        app.toolbars.buttons["完成"].firstMatch.tap()
        app.buttons["fc.feedback.submit"].tap()
        XCTAssertTrue(app.navigationBars["反馈详情"].waitForExistence(timeout: 60), "补充没提交成功")
        XCTAssertTrue(app.staticTexts["处理中"].waitForExistence(timeout: 5) || app.staticTexts["已关闭"].exists)
        shot(app, "7-补充后")
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name; a.lifetime = .keepAlways
        add(a)
    }
}
