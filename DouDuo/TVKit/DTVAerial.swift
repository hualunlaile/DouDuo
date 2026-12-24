// 电视桌面 Aerial（github.com/pengchujin/aerial-tv，MIT）：取官方最新安装包、装到电视、设为默认桌面、恢复原桌面。
// App 不打包也不改动它：每次从官网下载，验过官方签名才推给电视。设置 / 恢复步骤对应官方 tools/install.sh、tools/restore.sh，
// 存在电视上的备份键名也和官方一致，所以官方脚本能还原 App 设过的，反过来也行。
import Foundation

enum DTVAerial {
    static let package = "app.orchard.tv"
    static let litePackage = "app.orchard.tv.lite"
    static let activity = "app.orchard.tv/.MainActivity"
    static let guardService = "app.orchard.tv/app.orchard.tv.guard.HomeGuardService"
    static let listener = "app.orchard.tv/app.orchard.tv.guard.RevivalListener"
    /// 官方签名证书（2.35 的 standard / guard 和 Lite 1.55 都是这一张）
    static let certSHA256 = "e08962dceaab534210f4725ecb71e3d0906d60dc9da9f2c5fa3b1759874d6685"

    enum Flavor: String {
        case standard, homeGuard = "guard", lite
        var package: String { self == .lite ? DTVAerial.litePackage : DTVAerial.package }
    }

    /// 安卓 4.x 用 Lite；红米投影 mt5873 装声明了桌面的版本会卡开机（官方 #684），用 guard；其余 standard
    static func flavor(sdk: Int, model: String) -> Flavor {
        if sdk > 0, sdk < 21 { return .lite }
        return model == "mt5873" ? .homeGuard : .standard
    }

    // MARK: - 官方安装包

    /// 官网公布的最新版本号，如 `2.35`
    static func latestVersion() async throws -> String {
        func get(_ s: String) async -> Data? {
            let req = URLRequest(url: URL(string: s)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return d
        }
        func clean(_ s: String) -> String? {
            let v = s.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "v" }
            return !v.isEmpty && v.count < 16 && v.allSatisfy { $0.isNumber || $0 == "." } ? String(v) : nil
        }
        if let d = await get("https://aerial.qust.me/download/version.txt"), let v = clean(String(decoding: d, as: UTF8.self)) { return v }
        if let d = await get("https://api.github.com/repos/pengchujin/aerial-tv/releases/latest"),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let v = clean(o["tag_name"] as? String ?? "") { return v }
        throw DTVAdbError.failed("获取 Aerial 最新版本失败，请检查手机网络")
    }

    /// 官网下载，不行再用 GitHub；每次（包括用缓存）都验官方签名。`progress` 0…1
    static func fetchAPK(_ flavor: Flavor, version: String, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let name = "aerial-\(flavor.rawValue)"
        let cache = dir.appendingPathComponent("\(name)-\(version).apk")
        if let d = try? Data(contentsOf: cache), (try? DTVApkVerify.verify(d, certSHA256: certSHA256)) != nil { progress(1); return d }
        var refused = false
        for base in ["https://aerial.qust.me/download", "https://github.com/pengchujin/aerial-tv/releases/latest/download"] {
            try Task.checkCancellation()
            let req = URLRequest(url: URL(string: "\(base)/\(name).apk")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            guard let (file, resp) = try? await URLSession.shared.download(for: req, delegate: DTVProgressWatcher(progress)),
                  (resp as? HTTPURLResponse)?.statusCode == 200, let d = try? Data(contentsOf: file) else { continue }
            guard (try? DTVApkVerify.verify(d, certSHA256: certSHA256)) != nil else { refused = true; continue }
            // 旧版本的缓存顺手清掉
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("\(name)-") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            }
            try? d.write(to: cache, options: .atomic)
            progress(1)
            return d
        }
        try Task.checkCancellation()
        throw DTVAdbError.failed(refused ? "下载到的安装包不是 Aerial 官方签名，已停止安装" : "下载 Aerial 失败，请检查手机网络后重试")
    }
}

// MARK: - 电视上的状态

struct DTVAerialStatus: Equatable {
    var sdk = 0
    var model = ""
    /// 装着的版本（`2.35`、`2.35-guard`），nil = 没装
    var installed: String?
    var lite = false
    /// 系统默认桌面的组件名
    var home = ""
    /// 桌面守护（无障碍服务）正在运行
    var guardOn = false
    var isHome: Bool { home.hasPrefix(DTVAerial.package + "/") || home.hasPrefix(DTVAerial.litePackage + "/") }
    var takenOver: Bool { installed != nil && (isHome || guardOn) }
}

// MARK: - 装 / 设为桌面 / 恢复

struct DTVAerialSetup {
    let s: DTVAdbSession

    enum Takeover: Equatable {
        case home          // 系统认了：按主页键就是 Aerial
        case homeGuard     // 系统锁死自家桌面：靠桌面守护切回来
        case choose        // Lite：要用户在电视上按主页键自己选
    }

    @discardableResult
    private func sh(_ cmd: String, timeout: Double = 20) async throws -> String {
        try await s.shell(cmd, timeout: timeout).replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func has(_ pkg: String) async throws -> Bool { try await sh("pm path \(pkg)").contains("package:") }
    private func setting(_ ns: String, _ key: String) async throws -> String {
        let v = try await sh("settings get \(ns) \(key)")
        return v == "null" ? "" : v
    }
    private func put(_ ns: String, _ key: String, _ value: String) async throws { try await sh("settings put \(ns) \(key) \(Self.quote(value))") }
    static func quote(_ v: String) -> String { "'" + v.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// 冒号分隔的组件列表：加一项（已有就不动）/ 去掉几项，其他 App 的一项不丢
    static func adding(_ item: String, to list: String) -> String {
        let l = list.split(separator: ":").map(String.init)
        return (l.contains(item) ? l : l + [item]).joined(separator: ":")
    }
    static func removing(_ items: [String], from list: String) -> String {
        list.split(separator: ":").map(String.init).filter { !items.contains($0) }.joined(separator: ":")
    }

    private func resolveHome() async throws -> String {
        let out = try await sh("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME -c android.intent.category.DEFAULT")
        let last = out.split(separator: "\n").last.map(String.init) ?? ""
        return last.contains("/") && !last.contains(" ") ? last : ""
    }
    private func guardBound() async throws -> Bool {
        let out = try await sh("dumpsys accessibility | grep label=")
        return out.contains("label=Aerial") || out.contains("label=app.orchard.tv")
    }
    private func waitGuard(_ seconds: Int) async throws -> Bool {
        for _ in 0..<seconds {
            try await Task.sleep(for: .seconds(1))
            if try await guardBound() { return true }
        }
        return false
    }
    private func version(_ pkg: String) async throws -> String? {
        guard try await has(pkg) else { return nil }
        let out = try await sh("dumpsys package \(pkg) | grep versionName")
        guard let r = out.range(of: "versionName=") else { return "" }
        return String(out[r.upperBound...].prefix { !$0.isWhitespace })
    }

    func status() async throws -> DTVAerialStatus {
        var st = DTVAerialStatus()
        st.sdk = Int(try await sh("getprop ro.build.version.sdk")) ?? 0
        st.model = try await sh("getprop ro.product.model")
        st.installed = try await version(DTVAerial.package)
        if st.installed == nil, let v = try await version(DTVAerial.litePackage) { st.installed = v; st.lite = true }
        st.home = try await resolveHome()
        if st.installed != nil, !st.lite { st.guardOn = try await guardBound() }
        return st
    }

    /// 装官方最新版并打开。只装，不动默认桌面。返回装好后电视上的版本。
    func install(_ st: DTVAerialStatus, latest: String, onDownload: @escaping @Sendable (Double) -> Void,
                 onPush: @escaping @Sendable (Double) -> Void) async throws -> String {
        var flavor = DTVAerial.flavor(sdk: st.sdk, model: st.model)
        // 原来装的是 guard 版就继续用 guard
        if flavor == .standard, st.installed?.hasSuffix("-guard") == true { flavor = .homeGuard }
        var out = try await s.installRaw(apk: try await DTVAerial.fetchAPK(flavor, version: latest, progress: onDownload), progress: onPush)
        if !out.contains("Success"), flavor == .standard, Self.refusesLaunchers(out) {
            flavor = .homeGuard
            out = try await s.installRaw(apk: try await DTVAerial.fetchAPK(flavor, version: latest, progress: onDownload), progress: onPush)
        }
        guard out.contains("Success") else {
            if Self.refusesLaunchers(out) { throw DTVAdbError.failed("这台电视不允许从手机安装桌面类应用（TCL 常见）。可以把安装包拷到 U 盘，用电视的文件管理器安装") }
            throw DTVAdbError.failed(DTVAdbSession.friendly(out, app: "Aerial"))
        }
        guard let v = try await version(flavor.package) else { throw DTVAdbError.failed("电视说装好了，但没找到 Aerial，请重试") }
        try await launch(flavor.package)
        return v
    }

    static func refusesLaunchers(_ out: String) -> Bool { out.contains("VERIFICATION_FAILURE") || out.contains("has be disabled from pm") }

    private func launch(_ pkg: String) async throws {
        try await sh("am start -W -n \(pkg == DTVAerial.litePackage ? "\(pkg)/.HomeActivity" : DTVAerial.activity)", timeout: 30)
    }

    /// 提前编译，电视上更流畅；要几十秒，不支持就算了
    func optimize() async {
        try? await Task.sleep(for: .seconds(5))
        _ = try? await sh("cmd package compile -m speed -f \(DTVAerial.package)", timeout: 150)
    }

    // MARK: 设为默认桌面

    private func grant() async throws {
        let p = DTVAerial.package
        try await sh("pm grant \(p) android.permission.WRITE_SECURE_SETTINGS")
        for op in ["SYSTEM_ALERT_WINDOW", "REQUEST_INSTALL_PACKAGES", "GET_USAGE_STATS", "android:get_usage_stats", "ACCESS_RESTRICTED_SETTINGS",
                   "APP_AUTO_START", "APP_ASSOC_START", "AUTO_START", "ASSOC_START"] {
            try await sh("appops set \(p) \(op) allow")    // 有些只有特定品牌才认，不认就返回报错文字，不影响
        }
        try await sh("cmd notification allow_listener \(DTVAerial.listener)")
        let list = try await setting("secure", "enabled_notification_listeners")   // 安卓 6 / 7 没有 cmd
        if !list.contains(DTVAerial.listener) { try await put("secure", "enabled_notification_listeners", Self.adding(DTVAerial.listener, to: list)) }
    }

    func takeOver() async throws -> Takeover {
        let st = try await status()
        guard let v = st.installed else { throw DTVAdbError.failed("电视上还没装 Aerial，请先安装") }
        if st.lite { try await launch(DTVAerial.litePackage); return .choose }
        try await grant()

        if try await has("com.tcl.ttvs") {
            // TCL：开机直接进哪个 App
            let app = try await setting("system", "boot_app_componentname")
            if app != DTVAerial.activity {
                let mode = try await setting("system", "boot_app_mode")
                try await put("global", "aerial_boot_app_componentname", app.isEmpty ? "none" : app)
                try await put("global", "aerial_boot_app_mode", mode.isEmpty ? "none" : mode)
                if mode.isEmpty { try await put("system", "boot_app_mode", "boot_launcher") }
                try await put("system", "boot_app_componentname", DTVAerial.activity)
            }
        }
        try await launch(DTVAerial.package)

        if !v.hasSuffix("-guard") {
            let vidaa = try await has("com.jamdeo.tv.vod")
            // 海信：主页键 / 开机打开哪个桌面写在系统属性里
            var vt = try await sh("getprop persist.vt.use_home_pkg")
            if vt.isEmpty, vidaa { vt = "-" }
            if !vt.isEmpty, vt != DTVAerial.package {
                try await put("global", "aerial_vt_home_pkg", vt)
                try await sh("setprop persist.vt.use_home_pkg \(DTVAerial.package)")
            }
            if vidaa, st.sdk >= 30, try await sh("getprop persist.sys.boot.source_pkg").isEmpty {
                try await put("global", "aerial_boot_source_pkg", "-")
                try await sh("setprop persist.sys.boot.source_pkg \(DTVAerial.package)")
            }
            // 小米不走这条：有的固件认了之后按电源键不能待机（官方 #848），直接用桌面守护
            if try await !has("com.mitv.tvhome") {
                if !st.home.isEmpty, !st.isHome { try await put("global", Self.previousHomeKey, st.home) }
                let r = try await sh("cmd role add-role-holder --user 0 android.app.role.HOME \(DTVAerial.package) && echo role-ok")
                if !r.contains("role-ok") { try await sh("cmd package set-home-activity --user 0 \(DTVAerial.activity)") }
            }
            if try await resolveHome().hasPrefix(DTVAerial.package + "/") { return .home }
        }

        let cur = try await setting("secure", "enabled_accessibility_services")
        try await put("secure", "enabled_accessibility_services", Self.adding(DTVAerial.guardService, to: cur))
        try await put("secure", "accessibility_enabled", "1")
        if try await waitGuard(6) { return .homeGuard }
        try await sh("am force-stop \(DTVAerial.package)")
        try await Task.sleep(for: .seconds(3))
        try await launch(DTVAerial.package)
        if try await waitGuard(8) { return .homeGuard }
        throw DTVAdbError.failed("Aerial 已打开，但电视没有启动它的桌面守护。请到电视的安全 / 自启动 / 无障碍管理里允许 Aerial，再点一次「设为默认桌面」")
    }

    /// 两个 App 用同一个键名：哪个 App 设的桌面，另一个也能恢复
    private static let previousHomeKey = "guoduo_previous_home"

    // MARK: 恢复原桌面

    /// 把桌面还给电视。`uninstall` 顺便卸载。返回恢复后的默认桌面组件名。
    func restore(uninstall: Bool) async throws -> String {
        let p = DTVAerial.package
        if try await has(p) {
            // 先收回 Aerial 自己打开守护的能力，不然它会马上再打开
            try await sh("am broadcast -a \(p).CONFIG -n \(p)/.guard.ConfigReceiver --ez keep_adb false --ez own_screensaver false")
            try await sh("cmd notification disallow_listener \(DTVAerial.listener)")
            let l = try await setting("secure", "enabled_notification_listeners")
            if l.contains(DTVAerial.listener) { try await putOrDelete("enabled_notification_listeners", Self.removing([DTVAerial.listener], from: l)) }
            try await sh("pm revoke \(p) android.permission.WRITE_SECURE_SETTINGS")
            for op in ["SYSTEM_ALERT_WINDOW", "REQUEST_INSTALL_PACKAGES", "GET_USAGE_STATS", "android:get_usage_stats", "ACCESS_RESTRICTED_SETTINGS",
                       "APP_AUTO_START", "APP_ASSOC_START", "AUTO_START", "ASSOC_START"] { try await sh("appops set \(p) \(op) default") }
            try await sh("am force-stop \(p)")
        }
        if try await setting("secure", "screensaver_components").hasPrefix(p + "/") {
            try await put("secure", "screensaver_components", try await setting("secure", "screensaver_default_component"))
        }
        let cur = try await setting("secure", "enabled_accessibility_services")
        let rest = Self.removing([DTVAerial.guardService, "\(p)/.guard.HomeGuardService"], from: cur)
        if rest != cur { try await putOrDelete("enabled_accessibility_services", rest) }

        // TCL 开机项
        let bootApp = try await setting("global", "aerial_boot_app_componentname")
        if !bootApp.isEmpty {
            let mode = try await setting("global", "aerial_boot_app_mode")
            try await put("system", "boot_app_componentname", bootApp == "none" ? "" : bootApp)
            try await put("system", "boot_app_mode", mode == "none" ? "" : mode)
            try await sh("settings delete global aerial_boot_app_componentname; settings delete global aerial_boot_app_mode")
        } else if try await setting("system", "boot_app_componentname") == DTVAerial.activity {
            try await put("system", "boot_app_componentname", "")
        }
        // 海信系统属性
        if try await setting("global", "aerial_boot_source_pkg") == "-" {
            try await sh("setprop persist.sys.boot.source_pkg ''; settings delete global aerial_boot_source_pkg")
        }
        let vt = try await setting("global", "aerial_vt_home_pkg")
        if !vt.isEmpty {
            try await sh("setprop persist.vt.use_home_pkg \(vt == "-" ? "''" : Self.quote(vt)); settings delete global aerial_vt_home_pkg")
        } else if try await sh("getprop persist.vt.use_home_pkg") == p, try await has("com.jamdeo.tv.vod") {
            try await sh("setprop persist.vt.use_home_pkg com.jamdeo.tv.vod")
        }

        // 默认桌面还给原来那个
        try await sh("cmd role remove-role-holder --user 0 android.app.role.HOME \(p)")
        let previous = try await setting("global", Self.previousHomeKey)
        if !previous.isEmpty {
            if try await resolveHome() != previous { try await sh("cmd package set-home-activity --user 0 \(Self.quote(previous))") }
            try await sh("settings delete global \(Self.previousHomeKey)")
        }
        if try await has("com.mitv.tvhome"), try await resolveHome().hasPrefix(p + "/") {
            try await sh("cmd package set-home-activity --user 0 com.mitv.tvhome/.MainActivityUserMode")
        }
        if uninstall {
            for pkg in [p, DTVAerial.litePackage] where try await has(pkg) {
                let out = try await sh("pm uninstall \(pkg)", timeout: 60)
                guard out.contains("Success") else { throw DTVAdbError.failed("原桌面已恢复，但卸载 Aerial 失败：\(out.prefix(80))") }
            }
        }
        try await sh("input keyevent 3")
        return try await resolveHome()
    }

    private func putOrDelete(_ key: String, _ value: String) async throws {
        if value.isEmpty { try await sh("settings delete secure \(key)") } else { try await put("secure", key, value) }
    }
}
