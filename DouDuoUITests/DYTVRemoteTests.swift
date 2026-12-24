import XCTest

/// 电视遥控器。要给测试机地址才跑，会真的按键，只对测试机用：
/// `TEST_RUNNER_DOUDUO_TV_ADDR`（ip:抖多 TV 端口）、`TEST_RUNNER_DOUDUO_ADB_ADDR`（ip:调试端口）。
final class DYTVRemoteTests: XCTestCase {
    private func shot(_ app: XCUIApplication, _ n: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a)
    }
    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func openRemote(args: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DOUDUO_CHROME_MODE"] = "duoClassic"
        app.launchEnvironment["DOUDUO_HASHTAG_FIXTURE"] = "1"
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO", "-douduo_dismissed_update_v1", "9.9.9", "-duoduomain_tab_v1", "首页"] + args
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
        let link = app.buttons["settings.tvnow"].firstMatch
        for _ in 0..<10 where !(link.exists && link.isHittable) { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 5), "设置里没有遥控器入口"); link.tap()
        XCTAssertTrue(app.navigationBars["电视遥控器"].waitForExistence(timeout: 8))
        return app
    }
    private func press(_ app: XCUIApplication, _ k: String, wait: UInt32 = 3) {
        let b = app.buttons["tvpad.key.\(k)"].firstMatch
        for _ in 0..<5 where !(b.exists && b.isHittable) { app.swipeUp() }
        XCTAssertTrue(b.exists && b.isEnabled, "按键不可用 \(k)"); b.tap(); sleep(wait)
    }
    /// 回到能看见 e 的位置。已经看得见就不滑：在顶部再往下滑会把设置页整个关掉
    private func top(_ app: XCUIApplication, _ e: XCUIElement) {
        for _ in 0..<3 where !(e.exists && e.isHittable) { app.swipeDown() }
    }
    /// 进「遥控其他安卓电视」。搜到新电视时列表会往下挪，点空了就再点
    private func openPicker(_ app: XCUIApplication) -> XCUIElement {
        let other = any(app, "tvnow.other"), bar = app.navigationBars["遥控其他电视"]
        for _ in 0..<4 where !bar.exists {
            for _ in 0..<5 where !(other.exists && other.isHittable) { app.swipeUp() }
            other.tap(); _ = bar.waitForExistence(timeout: 4)
        }
        XCTAssertTrue(bar.exists, "没进入遥控其他电视")
        let ip = app.textFields["tvpick.address"].firstMatch
        for _ in 0..<5 where !(ip.exists && ip.isHittable) { app.swipeUp() }
        XCTAssertTrue(ip.waitForExistence(timeout: 5)); ip.tap()
        return ip
    }

    func testRemote() throws {
        let env = ProcessInfo.processInfo.environment
        guard let tv = env["DOUDUO_TV_ADDR"], let adb = env["DOUDUO_ADB_ADDR"] else { throw XCTSkip("没给测试机地址") }
        let app = openRemote()

        // 1. 填抖多 TV 地址，列表里看到正在播和互动数
        let manual = app.buttons["手动填电视地址"].firstMatch
        for _ in 0..<5 where !(manual.exists && manual.isHittable) { app.swipeUp() }
        manual.tap()
        let f = app.alerts.textFields.firstMatch
        XCTAssertTrue(f.waitForExistence(timeout: 5)); f.typeText(tv)
        app.alerts.buttons.allElementsBoundByIndex.first { $0.label != "取消" }?.tap()
        let digg = any(app, "tvnow.stat.digg")
        if !digg.waitForExistence(timeout: 10) { top(app, digg) }
        XCTAssertTrue(digg.waitForExistence(timeout: 10), "没显示点赞数")
        print("TVTEST 列表", any(app, "tvnow.title").label, any(app, "tvnow.stat.digg").label, any(app, "tvnow.stat.collect").label)
        shot(app, "1-list")

        // 2. 不靠抖多 TV，用调试地址连整机遥控
        let ip = openPicker(app)
        ip.typeText(adb); app.buttons["tvpick.connect"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["正在控制整个电视"].waitForExistence(timeout: 25), "没连上整机遥控")
        shot(app, "2-system")

        // 3. 回电视桌面，再一键打开抖多
        press(app, "home", wait: 5); top(app, app.staticTexts["正在控制整个电视"]); shot(app, "3-home")
        press(app, "app", wait: 14); top(app, app.staticTexts["正在控制整个电视"])
        XCTAssertTrue(any(app, "tvnow.stat.digg").waitForExistence(timeout: 25), "打开抖多后没显示正在播")
        shot(app, "4-douduo")

        // 4. 进播放页，手机上切下一条，标题要跟着变
        press(app, "ok", wait: 10); top(app, app.staticTexts["正在控制整个电视"])
        let next = app.buttons["tvpad.next"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 15), "播放页没有上一条、下一条")
        let before = any(app, "tvnow.title").label
        shot(app, "5-playing"); next.tap()
        let end = Date().addingTimeInterval(20)
        while Date() < end, any(app, "tvnow.title").label == before { usleep(500_000) }
        let after = any(app, "tvnow.title").label
        print("TVTEST 换条", before, "->", after)
        XCTAssertNotEqual(before, after, "换条后手机没更新"); shot(app, "6-next")

        // 5. 转发：弹出面板就停，不发给任何人
        app.buttons["tvnow.forward"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["复制链接"].firstMatch.waitForExistence(timeout: 20) || app.buttons["复制链接"].firstMatch.exists, "转发面板没出来")
        sleep(2); shot(app, "7-forward")
    }

    /// 没连过网络调试：只控制抖多，不弹授权，没有电源和「打开抖多」。
    /// `TEST_RUNNER_DOUDUO_TV_SEED` = 测试机的设备列表 JSON（十六进制），预置在第一位，免得按到局域网里别的电视。
    func testDouDuoOnly() throws {
        guard let seed = ProcessInfo.processInfo.environment["DOUDUO_TV_SEED"] else { throw XCTSkip("没给 DOUDUO_TV_SEED") }
        let app = openRemote(args: ["-douduo.tv.devices.v1", "<\(seed)>"])
        XCTAssertTrue(any(app, "tvnow.stat.digg").waitForExistence(timeout: 15), "没显示点赞数")
        app.buttons.matching(identifier: "tvnow.remote").element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["现在只能控制抖多"].waitForExistence(timeout: 8)); shot(app, "8-only")
        XCTAssertFalse(app.buttons["tvpad.key.power"].exists)
        XCTAssertFalse(app.buttons["tvpad.key.app"].exists)
        XCTAssertTrue(app.buttons["抖多首页"].exists)
        // 首页按右键换一条，手机要跟着换（按返回会弹「退出抖多？」）
        let before = any(app, "tvnow.title").label
        press(app, "right", wait: 1); top(app, app.staticTexts["现在只能控制抖多"])
        let end = Date().addingTimeInterval(15)
        while Date() < end, any(app, "tvnow.title").label == before { usleep(500_000) }
        XCTAssertNotEqual(before, any(app, "tvnow.title").label, "电视换条后手机没更新")
        XCTAssertFalse(any(app, "tvpad.note").exists, "按键报错")
    }

    /// 记着的电视连不上就不显示，能连上的照常显示。
    /// `TEST_RUNNER_DOUDUO_TV_MIXED` = 设备列表 JSON（十六进制）：一台「在线电视」、一台「离线电视」
    func testHideOffline() throws {
        guard let seed = ProcessInfo.processInfo.environment["DOUDUO_TV_MIXED"] else { throw XCTSkip("没给 DOUDUO_TV_MIXED") }
        let app = openRemote(args: ["-douduo.tv.devices.v1", "<\(seed)>"])
        let on = app.staticTexts["在线电视"], off = app.staticTexts["离线电视"]
        XCTAssertTrue(on.waitForExistence(timeout: 15), "连得上的没显示")
        for _ in 0..<12 { XCTAssertFalse(off.exists, "连不上的显示出来了"); sleep(1) }
        XCTAssertTrue(on.exists); shot(app, "hide-offline")
    }

    /// 电视没开抖多，但连过网络调试且调试口通：照样列出来，点进去是整机遥控；调试口不通的不列。
    /// `TEST_RUNNER_DOUDUO_ADB_OPEN` = 本机一个开着的端口
    func testSystemOnly() throws {
        guard let port = ProcessInfo.processInfo.environment["DOUDUO_ADB_OPEN"] else { throw XCTSkip("没给 DOUDUO_ADB_OPEN") }
        let app = openRemote(args: ["-douduo.tv.devices.v1", "<5b5d>", "-dtv.tv.recent.v1",
            "({host=\"127.0.0.1\";port=\"\(port)\";name=\"调试口通\";},{host=\"127.0.0.1\";port=\"5999\";name=\"调试口不通\";})"])
        XCTAssertTrue(app.staticTexts["调试口通"].waitForExistence(timeout: 10), "连过的电视没列出来")
        for _ in 0..<6 { XCTAssertFalse(app.staticTexts["调试口不通"].exists); sleep(1) }
        shot(app, "10-system-only")
        app.buttons["tvnow.system"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["调试口通"].waitForExistence(timeout: 8)); shot(app, "11-pad")
    }

    /// 连不上：给原因和重试，按键不可点
    func testUnreachable() throws {
        let app = openRemote(args: ["-douduo.tv.devices.v1", "<5b5d>"])   // 空列表，免得同地址的抖多 TV 混进来
        let ip = openPicker(app)
        ip.typeText("127.0.0.1:5999"); app.buttons["tvpick.connect"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["没连上电视"].waitForExistence(timeout: 20)); shot(app, "9-fail")
        XCTAssertFalse(app.buttons["tvpad.key.ok"].isEnabled)
        XCTAssertTrue(app.buttons["tvpad.system.on"].exists)
    }
}
