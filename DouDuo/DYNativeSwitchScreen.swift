// 设置 › 原生开关：把「改走原生接口」的功能逐项开关，方便一项一项调试。
// 关着 = 走原来的网页路径；开着 = 原生优先，原生确定没做成才退回网页。发送类一律不自动重发。
import SwiftUI

enum DYNativeSwitch: String, CaseIterable, Identifiable {
    case chatUI, forward
    case imText, conversationSetting, markRead, deleteMessage, stranger, dmBanner
    case liveRoomID, loginCookie, postRead

    var id: String { rawValue }

    var key: String {
        switch self {
        case .chatUI: "douduo_native_chat_ui_v1"
        case .forward: "douduo_native_forward_v1"
        case .imText: DYNative.imSendKey
        case .conversationSetting: "douduo_native_conv_setting_v1"
        case .markRead: "douduo_native_mark_read_v1"
        case .deleteMessage: "douduo_native_delete_msg_v1"
        case .stranger: "douduo_native_stranger_v1"
        case .dmBanner: "douduo_native_dm_banner_v1"
        case .liveRoomID: "douduo_native_live_room_v1"
        case .loginCookie: "douduo_native_login_check_v1"
        case .postRead: "douduo_native_post_read_v1"
        }
    }

    /// 全部验证过，默认全开；设置页不再露出开关页
    var defaultOn: Bool { true }

    /// 读接口与横幅默认开；所有自造 imapi 写操作（发文字、已读上报、置顶/免打扰、删消息）全部关闭并收敛回官方网页 IM SDK：
    /// 实证网页登录会话走自造 imapi 写接口（尤其进聊天即触发的 markRead）极易触发风控 {"decision":"KICK"} 直接吊销整份登录。
    /// 转发保持原生好友列表，真正发送交给后台网页分享框（见 DYForwardWebModel.send）。
    var on: Bool {
        switch self {
        case .imText: false
        case .markRead, .conversationSetting, .deleteMessage: false
        default: true
        }
    }

    var title: String {
        switch self {
        case .chatUI: "私信列表和聊天记录"
        case .forward: "转发视频给好友"
        case .imText: "私信发文字"
        case .conversationSetting: "置顶 / 免打扰"
        case .markRead: "已读上报"
        case .deleteMessage: "删除单条消息"
        case .stranger: "陌生人会话列表"
        case .dmBanner: "新私信横幅"
        case .liveRoomID: "直播间编号"
        case .loginCookie: "登录状态判断"
        case .postRead: "POST 形式的读接口"
        }
    }

    var subtitle: String {
        switch self {
        case .chatUI: "关掉后私信列表和聊天改回网页读取"
        case .forward: "关掉后转发改回网页分享框"
        case .imText: "进聊天马上能发，不等网页输入框连上"
        case .conversationSetting: "聊天设置和列表置顶直接调接口"
        case .markRead: "看过的会话直接上报已读"
        case .deleteMessage: "长按自己这边的气泡删除"
        case .stranger: "不用展开网页里的陌生人面板"
        case .dmBanner: "按原生会话轮询弹横幅（约 20 秒一轮）"
        case .liveRoomID: "进直播间不等页面加载就能发言点赞"
        case .loginCookie: "直接读登录 cookie，不问网页"
        case .postRead: "私信用户资料、合集列表、评论翻译"
        }
    }

    var icon: String {
        switch self {
        case .chatUI: "bubble.left.and.bubble.right.fill"
        case .forward: "arrowshape.turn.up.right.fill"
        case .imText: "paperplane.fill"
        case .conversationSetting: "pin.fill"
        case .markRead: "checkmark.circle.fill"
        case .deleteMessage: "trash.fill"
        case .stranger: "person.crop.circle.badge.questionmark"
        case .dmBanner: "bell.badge.fill"
        case .liveRoomID: "dot.radiowaves.left.and.right"
        case .loginCookie: "person.badge.key.fill"
        case .postRead: "tray.and.arrow.down.fill"
        }
    }
}

struct DYNativeSwitchScreen: View {
    @State private var values: [DYNativeSwitch: Bool] = [:]

    var body: some View {
        List {
            Section {
                ForEach([DYNativeSwitch.chatUI, .forward]) { row($0) }
            } header: { Text("已验证") } footer: {
                Text("这两项已经在用，默认打开。")
            }
            Section {
                ForEach([DYNativeSwitch.imText, .conversationSetting, .markRead, .deleteMessage, .stranger, .dmBanner]) { row($0) }
            } header: { Text("私信") } footer: {
                Text("发文字、置顶、已读、删消息都是写操作，有被抖音判异常、作废登录的可能。一次只开一项，用一阵没掉登录再开下一项。")
            }
            Section {
                ForEach([DYNativeSwitch.liveRoomID, .loginCookie, .postRead]) { row($0) }
            } header: { Text("其他") } footer: {
                Text("「POST 形式的读接口」以前同类请求出现过 403 和作废登录。原生没拿到数据会自动退回网页。")
            }

            Section {
                Button("全部恢复默认", role: .destructive) {
                    for s in DYNativeSwitch.allCases { UserDefaults.standard.removeObject(forKey: s.key) }
                    values = [:]
                    DYLiveModel.log("DDNATIVESWITCH reset")
                }
                .accessibilityIdentifier("settings.native.reset")
            }
        }
        .navigationTitle("原生开关")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ s: DYNativeSwitch) -> some View {
        DDSettingRow(icon: s.icon, tint: DDSettingTint.green, title: s.title, subtitle: s.subtitle) {
            Toggle(s.title, isOn: Binding(
                get: { values[s] ?? s.on },
                set: { v in
                    UserDefaults.standard.set(v, forKey: s.key)
                    values[s] = v
                    DYLiveModel.log("DDNATIVESWITCH \(s.rawValue)=\(v)")
                }))
                .labelsHidden().tint(Color(uiColor: .systemGreen))
                .accessibilityIdentifier("settings.native." + s.rawValue)
        }
    }
}
