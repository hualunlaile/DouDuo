import SwiftUI

/// 完整设置页：「更多 → 设置」点进来。首页只留常用项和分类入口，细项在各自的二级页（下面的 *SettingsPage）。
/// 行样式与 GuoDuo 一致：苹果设置同款分组定色图标块、绿色开关 + 标题 / 小字说明 + 右侧控件。
/// 当前视频相关的操作（转发 / 不感兴趣 / 下载 / 倍速 / 静音 / 听书 / 自动连播 / 发弹幕）和铺满宽度都在播放页菜单，这里不重复。
struct DYSettingsScreen: View {
    /// 清缓存后让宿主把当前视频重新挂回播放器
    var onCacheCleared: () -> Void = {}
    var offlineCandidateSource: ((Int) async throws -> [DYAweme])?
    var offlineInteractionBridge: DouyinBridge?

    @Environment(\.dismiss) private var dismiss
    @AppStorage(DDAppearance.key) private var appearance = DDAppearance.dark.rawValue
    @AppStorage(DDChromeMode.key) private var chromeMode = DDChromeMode.classic.rawValue
    @State private var cacheBytes: Int64?
    @State private var feedback = FCFeedbackStore.shared
    @ObservedObject private var notices = ODNoticeStore.shared

    private var unread: Int { feedback.unreadCount + notices.unread }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    DDSettingRow(icon: "circle.lefthalf.filled", tint: DDSettingTint.gray, title: "外观") {
                        Picker("外观", selection: $appearance) {
                            ForEach(DDAppearance.allCases) { mode in
                                Text(mode.title).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 192)
                        .accessibilityIdentifier("settings.appearance")
                    }
                    DDSettingRow(icon: "rectangle.3.group.fill", tint: DDSettingTint.gray, title: "界面模式") {
                        Picker("界面模式", selection: $chromeMode) {
                            ForEach(DDChromeMode.availableCases) { m in
                                Label(m.title, systemImage: m.symbol).tag(m.rawValue)
                            }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("settings.chrome")
                    }
                    NavigationLink { DYCapsuleSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "capsule.portrait", tint: DDSettingTint.gray, title: "胶囊与状态栏",
                                     subtitle: "位置、大小、颜色、进度圈、时间电池") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.group.capsule")
                } header: { Text("界面") }

                Section {
                    NavigationLink { DYPlaybackSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "play.rectangle.fill", tint: DDSettingTint.orange, title: "播放与清晰度",
                                     subtitle: "清晰度、静音、画中画、省电") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.group.playback")
                    NavigationLink { DYDanmakuGestureSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "text.bubble.fill", tint: DDSettingTint.orange, title: "弹幕与手势",
                                     subtitle: "弹幕样式、双指滑动") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.group.danmaku")
                    NavigationLink { DYFeedSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "sparkles.rectangle.stack.fill", tint: DDSettingTint.blue, title: "推荐内容",
                                     subtitle: "屏蔽词、横竖屏、直播、广告、商品") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.group.feed")
                    NavigationLink { DYMessageSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "bell.badge.fill", tint: DDSettingTint.red, title: "私信与续火花",
                                     subtitle: "私信横幅、自动续火花") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.group.messages")
                } header: { Text("播放与内容") }

                Section {
                    NavigationLink {
                        DYOfflineDownloadScreen(candidateSource: offlineCandidateSource, interactionBridge: offlineInteractionBridge)
                    } label: {
                        DDSettingRow(icon: "tray.and.arrow.down.fill", tint: DDSettingTint.green, title: "离线视频") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.cache.offline")
                    NavigationLink {
                        DYStorageScreen(onCleared: onCacheCleared)
                    } label: {
                        DDSettingRow(icon: "externaldrive.fill", tint: DDSettingTint.green, title: "储存空间", subtitle: "视频缓存、离线视频") {
                            if let cacheBytes {
                                Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))
                                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.storage")
                } header: { Text("存储") }

                Section {
                    NavigationLink { DYTVSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "tv.fill", tint: DDSettingTint.blue, title: "电视与壁纸",
                                     subtitle: "遥控器、安装到电视、桌面、壁纸广场") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.group.tv")
                } header: { Text("电视") }

                Section {
                    NavigationLink { DYHelpSettingsPage(close: { dismiss() }) } label: {
                        DDSettingRow(icon: "exclamationmark.bubble.fill", tint: DDSettingTint.blue, title: "反馈与通知",
                                     subtitle: "问题反馈、处理进度、新功能") {
                            if unread > 0 {
                                Text("\(unread)").font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                                    .frame(minWidth: 20, minHeight: 20).background(Color.red, in: Capsule())
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.group.help")
                    NavigationLink {
                        DDAboutScreen()
                    } label: {
                        DDSettingRow(icon: "info.circle.fill", tint: DDSettingTint.gray, title: "关于抖多") {
                            Text("v\(DDUpdateChecker.currentVersion)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("douyin.about.entry")
                } header: { Text("关于") }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            // 苹果设置同款：菜单当前值灰色，开关绿色
            .tint(.secondary)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("settings.done")
                }
            }
            .task { await loadCacheSize() }
        }
    }

    /// 只算缓存（视频 + 离线 + 图片 + 网页数据），不含 App 本体
    private func loadCacheSize() async {
        guard let u = try? await DYStorageFiles.shared.scan() else { return }
        cacheBytes = [.video, .offline, .images, .web].reduce(Int64(0)) { $0 + (u.categories[$1] ?? 0) }
    }
}

/// 二级设置页的公共外观：小标题 + 右上角「完成」直接关掉整个设置
private struct DDSettingsPage: ViewModifier {
    let title: String
    let close: () -> Void
    func body(content: Content) -> some View {
        content
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .tint(.secondary)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { close() }.accessibilityIdentifier("settings.done")
                }
            }
    }
}

/// 设置 → 胶囊与状态栏
private struct DYCapsuleSettingsPage: View {
    let close: () -> Void
    @AppStorage(DDChromeMode.key) private var chromeMode = DDChromeMode.classic.rawValue
    @AppStorage(DYConceptMetrics.railGlassKey) private var conceptRailGlass = true
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleLeft = false
    @AppStorage(DYNavTint.key) private var navTint = DYNavTint.black.rawValue
    @AppStorage(DYDuoStatusPrefs.alignOuterKey) private var alignOuter = false
    @AppStorage(DYDuoStatusPrefs.alignInnerKey) private var alignInner = true
    @AppStorage(DYCameraCutout.key) private var islandRing = true
    @AppStorage(DYDuoStatusPrefs.outerShowKey) private var outerStatusShown = false
    @AppStorage(DYDuoStatusPrefs.barImmersiveHideKey) private var barImmersiveHide = false

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "arrow.left.arrow.right", tint: DDSettingTint.gray, title: "胶囊靠左",
                             subtitle: capsuleLeft ? "按钮列和导航胶囊贴在屏幕左缘" : "按钮列和导航胶囊贴在屏幕右缘") {
                    Toggle("胶囊靠左", isOn: $capsuleLeft).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.capsuleLeft")
                }
            } footer: {
                if !DDChromeMode.isConceptRail(chromeMode) {
                    Text("界面模式选「概念」或「TikTok 概念版」后，这里会出现胶囊大小、颜色和图标设置。")
                }
            }

            if DDChromeMode.isConceptRail(chromeMode) {
                Section {
                    if chromeMode == DDChromeMode.conceptRail.rawValue {
                        DDSettingRow(icon: "capsule.portrait", tint: DDSettingTint.gray, title: "按钮胶囊",
                                     subtitle: conceptRailGlass ? "上方互动按钮显示玻璃背景" : "上方互动按钮只显示图标") {
                            Toggle("按钮胶囊", isOn: $conceptRailGlass).labelsHidden().tint(Color(uiColor: .systemGreen))
                                .accessibilityIdentifier("settings.conceptRailGlass")
                        }
                    }
                    DYCapsuleSizeRow(close: close)
                    NavigationLink {
                        DYNavTintScreen()
                    } label: {
                        DDSettingRow(icon: "paintpalette", tint: DDSettingTint.gray, title: "导航胶囊颜色",
                                     subtitle: (DYNavTint(rawValue: navTint) ?? .black).title) { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.navTint")
                    NavigationLink {
                        DYConceptNavSlotsScreen()
                    } label: {
                        DDSettingRow(icon: "square.grid.3x1.below.line.grid.1x2", tint: DDSettingTint.gray, title: "导航胶囊图标",
                                     subtitle: "自定义下方导航按钮") { EmptyView() }
                    }
                    .accessibilityIdentifier("settings.navSlots")
                    if DYDuoMetrics.isDuoHardware, !capsuleLeft {
                            DDSettingRow(icon: "iphone.gen3", tint: DDSettingTint.gray, title: "外屏菜单对齐时间 / 电池",
                                         subtitle: "外屏横放时，胶囊与状态栏对齐") {
                                Toggle("外屏菜单对齐时间 / 电池", isOn: $alignOuter).labelsHidden().tint(Color(uiColor: .systemGreen))
                                    .accessibilityIdentifier("settings.duoAlignOuter")
                            }
                            DDSettingRow(icon: "ipad.landscape", tint: DDSettingTint.gray, title: "内屏菜单对齐时间 / 电池",
                                         subtitle: "展开横放时，胶囊与状态栏对齐") {
                                Toggle("内屏菜单对齐时间 / 电池", isOn: $alignInner).labelsHidden().tint(Color(uiColor: .systemGreen))
                                    .accessibilityIdentifier("settings.duoAlignInner")
                            }
                    }
                } header: { Text("胶囊") }
            }

            Section {
                DDSettingRow(icon: "circle.dashed", tint: DDSettingTint.gray, title: "灵动岛进度圈",
                             subtitle: "沉浸模式、概念模式横屏播放时，进度绕着灵动岛 / 前摄画一圈彩虹") {
                    Toggle("灵动岛进度圈", isOn: $islandRing).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.islandRing")
                }
                if DYDuoMetrics.isDuoHardware {
                    DDSettingRow(icon: "clock", tint: DDSettingTint.gray, title: "外屏显示时间 / 电池",
                                 subtitle: outerStatusShown ? "合上用外屏时，播放中也一直显示" : "合上用外屏播放时藏起来，画面更干净") {
                        Toggle("外屏显示时间 / 电池", isOn: $outerStatusShown).labelsHidden().tint(Color(uiColor: .systemGreen))
                            .accessibilityIdentifier("settings.duoOuterStatus")
                    }
                } else {
                    DDSettingRow(icon: "clock", tint: DDSettingTint.gray, title: "沉浸时隐藏时间 / 电池",
                                 subtitle: barImmersiveHide ? "沉浸模式播放时藏起来，暂停后恢复" : "沉浸模式播放时照常显示") {
                        Toggle("沉浸时隐藏时间 / 电池", isOn: $barImmersiveHide).labelsHidden().tint(Color(uiColor: .systemGreen))
                            .accessibilityIdentifier("settings.barImmersiveHideStatus")
                    }
                }
            } header: { Text("进度与状态栏") }
        }
        .modifier(DDSettingsPage(title: "胶囊与状态栏", close: close))
    }
}

/// 设置 → 播放与清晰度
private struct DYPlaybackSettingsPage: View {
    let close: () -> Void
    @AppStorage(DYVideoQuality.wifiKey) private var wifiQuality = DYVideoQuality.auto.rawValue
    @AppStorage(DYVideoQuality.cellularKey) private var cellularQuality = DYVideoQuality.auto.rawValue
    @AppStorage(DYLetterboxFill.key) private var letterboxBlur = DYLetterboxFill.defaultOn
    @AppStorage(DDFrameRateCap.key) private var cap60 = false
    @AppStorage(DYLaunchMute.key) private var launchMuted = false
    @AppStorage(DYAutoPiP.storageKey) private var autoPiP = false

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "wifi", tint: DDSettingTint.blue, title: "Wi-Fi 清晰度") {
                    Picker("Wi-Fi 清晰度", selection: $wifiQuality) {
                        ForEach(DYVideoQuality.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.quality.wifi")
                }
                DDSettingRow(icon: "antenna.radiowaves.left.and.right", tint: DDSettingTint.blue, title: "蜂窝数据清晰度") {
                    Picker("蜂窝数据清晰度", selection: $cellularQuality) {
                        ForEach(DYVideoQuality.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.quality.cellular")
                }
            } header: { Text("清晰度") } footer: {
                Text("自动：用这条视频最清晰的一档。选固定清晰度时，没有这一档就用比它低的最近一档。")
            }

            Section {
                DDSettingRow(icon: "sun.max.fill", tint: DDSettingTint.orange, title: "黑边填充",
                             subtitle: "没铺满时用封面模糊铺底；关掉为纯黑") {
                    Toggle("黑边填充", isOn: $letterboxBlur).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.letterbox")
                }
                DDSettingRow(icon: "leaf.fill", tint: DDSettingTint.orange, title: "省电帧率",
                             subtitle: "划视频的收尾动画最多 60 帧，省电少发热；手指拖动时不受影响") {
                    Toggle("省电帧率", isOn: $cap60).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.cap60")
                }
                DDSettingRow(icon: "speaker.slash.fill", tint: DDSettingTint.orange, title: "打开时默认静音", subtitle: "不打断正在放的音乐") {
                    Toggle("打开时默认静音", isOn: $launchMuted).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.launch.muted")
                }
                DDSettingRow(icon: "pip.enter", tint: DDSettingTint.orange, title: "离开应用时自动画中画") {
                    Toggle("离开应用时自动画中画", isOn: $autoPiP).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.autoPip")
                }
            } header: { Text("播放") }
        }
        .modifier(DDSettingsPage(title: "播放与清晰度", close: close))
    }
}

/// 设置 → 弹幕与手势
private struct DYDanmakuGestureSettingsPage: View {
    let close: () -> Void
    @AppStorage("douyin_danmaku_v1") private var danmakuEnabled = true
    @AppStorage(DYDanmakuPolicy.densityKey) private var density = DYDanmakuPolicy.Density.standard.rawValue
    @AppStorage(DYDanmakuStyle.fontSizeKey) private var danmakuFontSize = DYDanmakuStyle.defaultFontSize
    @AppStorage(DYDanmakuStyle.opacityKey) private var danmakuOpacity = DYDanmakuStyle.defaultOpacity
    @AppStorage(DYDanmakuEntry.key) private var danmakuEntryOn = DYDanmakuEntry.defaultOn

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "text.bubble.fill", tint: DDSettingTint.orange, title: "显示弹幕") {
                    Toggle("显示弹幕", isOn: $danmakuEnabled).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("douyin.danmaku.enabled")
                }
                if danmakuEnabled {
                    DDSettingRow(icon: "line.3.horizontal.decrease", tint: DDSettingTint.orange, title: "弹幕密度") {
                        Picker("弹幕密度", selection: $density) {
                            ForEach(DYDanmakuPolicy.Density.allCases) { Text($0.title).tag($0.rawValue) }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("douyin.danmaku.density")
                    }
                    DDSettingRow(icon: "textformat.size", tint: DDSettingTint.orange, title: "弹幕字体大小", subtitle: "\(Int(danmakuFontSize.rounded())) pt") {
                        Slider(value: $danmakuFontSize, in: DYDanmakuStyle.fontSizeRange, step: 1)
                            .frame(width: 150)
                            .accessibilityIdentifier("douyin.danmaku.fontSize")
                    }
                    DDSettingRow(icon: "circle.lefthalf.filled", tint: DDSettingTint.orange, title: "弹幕透明度", subtitle: "\(Int((danmakuOpacity * 100).rounded()))%") {
                        Slider(value: $danmakuOpacity, in: DYDanmakuStyle.opacityRange, step: 0.05)
                            .frame(width: 150)
                            .accessibilityIdentifier("douyin.danmaku.opacity")
                    }
                }
                DDSettingRow(icon: "character.bubble", tint: DDSettingTint.orange, title: "「弹」按钮",
                             subtitle: "在博主名上方显示发弹幕快捷按钮") {
                    Toggle("「弹」按钮", isOn: $danmakuEntryOn).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.danmakuEntry")
                }
            } header: { Text("弹幕") }

            Section {
                DYTwoFingerSettingRow(dir: .up, symbol: "arrow.up", title: "双指上滑")
                DYTwoFingerSettingRow(dir: .down, symbol: "arrow.down", title: "双指下滑")
                DYTwoFingerSettingRow(dir: .left, symbol: "arrow.left", title: "双指左滑")
                DYTwoFingerSettingRow(dir: .right, symbol: "arrow.right", title: "双指右滑")
            } header: { Text("手势") } footer: {
                Text("在首页用两根手指滑动时触发。默认：上滑作者主页，下滑进出沉浸，左右滑切换分类。")
            }
        }
        .modifier(DDSettingsPage(title: "弹幕与手势", close: close))
    }
}

/// 设置 → 推荐内容
private struct DYFeedSettingsPage: View {
    let close: () -> Void
    @AppStorage(DYHashtagFilter.storageKey) private var blockedHashtags = ""
    @AppStorage("douyin_wide_landscape_v1") private var landscapeOnly = false
    @AppStorage("douyin_portrait_mix_v1") private var portraitMix = false
    @AppStorage(DYFeedExtras.liveKey) private var feedLive = true
    @AppStorage(DYFeedExtras.adKey) private var feedAds = true
    @AppStorage(DYFeedExtras.productKey) private var feedProduct = true

    var body: some View {
        List {
            Section {
                NavigationLink {
                    DYHashtagFilterScreen(currentTags: [], embedded: true)
                } label: {
                    DDSettingRow(icon: "eye.slash.fill", tint: DDSettingTint.blue, title: "按关键词屏蔽视频") {
                        let n = DYHashtagFilter(rawValue: blockedHashtags).tags.count
                        Text(n == 0 ? "未设置" : "已屏蔽 \(n) 个").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("douyin.hashtags.manage")
                DDSettingRow(icon: "rectangle.landscape.rotate", tint: DDSettingTint.blue, title: "横屏时只放横屏内容", subtitle: "横着拿或展开大屏时") {
                    Toggle("横屏时只放横屏内容", isOn: $landscapeOnly).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("douyin.landscape.only")
                }
                DDSettingRow(icon: "rectangle.portrait.fill", tint: DDSettingTint.blue, title: "竖屏时固定 70% 竖屏视频", subtitle: "关掉按抖音推荐原顺序") {
                    Toggle("竖屏时固定 70% 竖屏视频", isOn: $portraitMix).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.portrait.mix")
                }
                DDSettingRow(icon: "dot.radiowaves.left.and.right", tint: DDSettingTint.blue, title: "推荐里插入直播间") {
                    Toggle("推荐里插入直播间", isOn: $feedLive).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.feed.live")
                }
                DDSettingRow(icon: "megaphone.fill", tint: DDSettingTint.blue, title: "推荐里显示广告") {
                    Toggle("推荐里显示广告", isOn: $feedAds).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.feed.ads")
                }
                DDSettingRow(icon: "cart.fill", tint: DDSettingTint.blue, title: "显示视频商品", subtitle: "带货视频上的小黄车") {
                    Toggle("显示视频商品（小黄车）", isOn: $feedProduct).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.feed.product")
                }
            }
        }
        .modifier(DDSettingsPage(title: "推荐内容", close: close))
    }
}

/// 设置 → 私信与续火花
private struct DYMessageSettingsPage: View {
    let close: () -> Void
    @AppStorage(DYDMNotificationSettings.notifyKey) private var dmNotifications = true

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "bell.badge.fill", tint: DDSettingTint.red, title: "应用内私信通知", subtitle: "App 内收到私信时顶部弹横幅") {
                    Toggle("应用内私信通知", isOn: $dmNotifications).labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.dm.notify")
                }
                NavigationLink {
                    DYStreakSettingsScreen()
                } label: {
                    DDSettingRow(icon: "flame.fill", tint: DDSettingTint.orange, title: "自动续火花",
                                 subtitle: "每天检查一次，今天还没聊过的会话才发") {
                        EmptyView()
                    }
                }
                .accessibilityIdentifier("settings.streak")
            }
        }
        .modifier(DDSettingsPage(title: "私信与续火花", close: close))
    }
}

/// 设置 → 电视与壁纸
private struct DYTVSettingsPage: View {
    let close: () -> Void
    var body: some View { DTVSettingsList().modifier(DDSettingsPage(title: "电视与壁纸", close: close)) }
}

/// 设置 → 反馈与通知
private struct DYHelpSettingsPage: View {
    let close: () -> Void
    @State private var feedback = FCFeedbackStore.shared
    @ObservedObject private var notices = ODNoticeStore.shared
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { theme.accent.color(for: scheme) }

    var body: some View {
        List {
            Section {
                NavigationLink { FCFeedbackScreen() } label: {
                    DDSettingRow(icon: "exclamationmark.bubble.fill", tint: DDSettingTint.blue, title: "问题反馈", subtitle: "遇到 Bug 或有建议，告诉开发者") { EmptyView() }
                }
                .accessibilityIdentifier("settings.feedback")
                NavigationLink { FCMyFeedbackScreen() } label: {
                    DDSettingRow(icon: "tray.full.fill", tint: DDSettingTint.blue, title: "我的反馈",
                                 subtitle: feedback.unreadCount > 0 ? "有 \(feedback.unreadCount) 条新进度" : nil) {
                        if feedback.unreadCount > 0 {
                            Text("\(feedback.unreadCount)").font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                                .frame(minWidth: 20, minHeight: 20).background(accent, in: Capsule())
                        } else if feedback.records.count > 0 {
                            Text("\(feedback.records.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("settings.myFeedback")
                NavigationLink { ODNoticesScreen(accent: accent) } label: {
                    DDSettingRow(icon: "bell.badge.fill", tint: DDSettingTint.blue, title: "通知",
                                 subtitle: notices.unread > 0 ? "有 \(notices.unread) 条新通知" : "新功能、使用教程") {
                        if notices.unread > 0 {
                            Text("\(notices.unread)").font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                                .frame(minWidth: 20, minHeight: 20).background(Color.red, in: Capsule())
                        }
                    }
                }
                .accessibilityIdentifier("settings.notices")
            }
        }
        .modifier(DDSettingsPage(title: "反馈与通知", close: close))
    }
}

/// 设置图标块只用这 5 个系统色（苹果设置同款），按分组定色，不一行一个色
enum DDSettingTint {
    static let gray = Color(uiColor: .systemGray)
    static let blue = Color(uiColor: .systemBlue)
    static let orange = Color(uiColor: .systemOrange)
    static let green = Color(uiColor: .systemGreen)
    static let red = Color(uiColor: .systemRed)
}

/// 关于：版本、本版更新内容、开源仓库
struct DDAboutScreen: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var showNotes = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image("FamilyDouDuo").resizable().scaledToFill()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    Text("抖多").font(.title2.weight(.bold))
                    Text("版本 \(DDAppVersion.display)")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityIdentifier("douyin.about.version")
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            // 关注我们 / 我们的其他 App 等：内容从官网 oneduo.app/about/about.json 拉
            ODAboutSections(app: "douduo")
            Section {
                Button { showNotes = true } label: {
                    DDSettingRow(icon: "sparkles", tint: DDSettingTint.blue, title: "本版更新内容") { link }
                }
                .accessibilityIdentifier("douyin.about.notes")
                Button { openURL(DDUpdateChecker.repoURL) } label: {
                    DDSettingRow(icon: "chevron.left.forwardslash.chevron.right", tint: DDSettingTint.gray, title: "抖多开源仓库",
                                 subtitle: DDUpdateChecker.repo) { link }
                }
                .accessibilityIdentifier("douyin.about")
            } header: { Text("版本") }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showNotes) {
            DDReleaseNotesSheet(mode: .whatsNew(DDUpdateChecker.currentVersion))
        }
    }

    private var link: some View {
        Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
    }
}

/// 「更多」菜单里的设置入口：点一下打开完整设置页（不再是层层子菜单）。
struct DYSettingsButton: View {
    @Environment(\.dyOpenSettings) private var open
    var body: some View {
        if let open {
            Button("设置", systemImage: "gearshape") { open() }
                .accessibilityIdentifier("douyin.settings")
        }
    }
}

extension EnvironmentValues {
    @Entry var dyOpenSettings: (() -> Void)? = nil
}


/// 双指手势设置行：一个方向一行，选这个方向触发的动作（存 UserDefaults，首页下次手势起生效）。
private struct DYTwoFingerSettingRow: View {
    let dir: DYTwoFingerSwipe.Direction
    let symbol: String
    let title: String
    @AppStorage private var choice: String

    init(dir: DYTwoFingerSwipe.Direction, symbol: String, title: String) {
        self.dir = dir
        self.symbol = symbol
        self.title = title
        _choice = AppStorage(wrappedValue: DYTwoFingerSwipe.Choice.standard.rawValue, DYTwoFingerSwipe.storageKey(dir))
    }

    var body: some View {
        DDSettingRow(icon: symbol, tint: DDSettingTint.orange, title: title) {
            Picker(title, selection: $choice) {
                ForEach(DYTwoFingerSwipe.Choice.allCases) { c in
                    Text(c.title).tag(c.rawValue)
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("settings.twoFinger.\(dir)")
        }
    }
}

/// 设置 → 胶囊大小：点一下关掉设置回到首页，屏幕中间出调节滑块，直接看首页上的真胶囊变大变小
struct DYCapsuleSizeRow: View {
    /// 关掉整个设置（这一行在二级页里，系统的 dismiss 只会退一层）
    let close: () -> Void
    @State private var size = DYCapsuleSize.shared

    var body: some View {
        Button {
            close()
            // 等设置页收下去再出滑块
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { size.adjusting = true }
            }
        } label: {
            DDSettingRow(icon: "plus.magnifyingglass", tint: DDSettingTint.gray, title: "胶囊大小",
                         subtitle: size.user > 0 ? "已手动调整" : (DYDuoMetrics.isDuoHardware ? "自动：展开内屏时放大" : "自动")) {
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.capsuleSize")
    }
}

/// 首页中间的胶囊大小滑块（挂在 App 根视图上，设置页关掉后浮在首页正中）
struct DYCapsuleSizeAdjuster: ViewModifier {
    @State private var size = DYCapsuleSize.shared

    func body(content: Content) -> some View {
        content.overlay {
            if size.adjusting {
                ZStack {
                    // 点空白处也算完成
                    Color.black.opacity(0.001).ignoresSafeArea()
                        .onTapGesture { close() }
                    panel
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
        }
    }

    private var panel: some View {
        VStack(spacing: 14) {
            Text("胶囊大小").font(.headline).foregroundStyle(.white)
            HStack(spacing: 12) {
                Image(systemName: "capsule.portrait").font(.footnote).foregroundStyle(.white.opacity(0.7))
                Slider(value: Binding(get: { size.value },
                                      set: { size.user = ($0 * 20).rounded() / 20 }),
                       in: DYCapsuleSize.range, step: 0.05)
                    .tint(.white)
                    .accessibilityIdentifier("capsuleSize.slider")
                Image(systemName: "capsule.portrait").font(.title2).foregroundStyle(.white.opacity(0.7))
            }
            HStack(spacing: 12) {
                Button("恢复自动") { withAnimation(.easeOut(duration: 0.2)) { size.user = 0 } }
                    .buttonStyle(.bordered).tint(.white)
                    .disabled(size.user == 0)
                    .accessibilityIdentifier("capsuleSize.auto")
                Button("完成") { close() }
                    .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                    .accessibilityIdentifier("capsuleSize.done")
            }
            .font(.subheadline.weight(.semibold))
        }
        .padding(20)
        .frame(maxWidth: 320)
        .glassEffect(.regular.tint(Color.black.opacity(0.55)), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 40)
        .sensoryFeedback(.selection, trigger: size.value)
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.2)) { size.adjusting = false }
    }
}
