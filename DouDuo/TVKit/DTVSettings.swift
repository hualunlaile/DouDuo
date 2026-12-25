// 设置 → 电视与壁纸：两个 App 同一份列表，外面各自套自己的标题栏。
import SwiftUI

struct DTVSettingsList: View {
    var body: some View {
        List {
            Section {
                NavigationLink { DTVRemoteScreen() } label: {
                    DTVSettingRow(icon: "appletvremote.gen4.fill", tint: DTVTheme.settingBlue, title: "电视遥控器", subtitle: DTVApp.remoteSubtitle) { EmptyView() }
                }
                .accessibilityIdentifier("settings.tvnow")
                NavigationLink { DTVInstallView() } label: {
                    DTVSettingRow(icon: "square.and.arrow.down.fill", tint: DTVTheme.settingBlue, title: "安装到电视",
                                  subtitle: "局域网找安卓电视，把应用直接装过去") { EmptyView() }
                }
                .accessibilityIdentifier("settings.tvInstall")
                NavigationLink { DTVDesktopView() } label: {
                    DTVSettingRow(icon: "sparkles.tv.fill", tint: DTVTheme.settingBlue, title: "电视桌面", subtitle: "给电视装 Aerial 桌面，随时能恢复") { EmptyView() }
                }
                .accessibilityIdentifier("settings.tvDesktop")
                NavigationLink { DTVWallpaperView() } label: {
                    DTVSettingRow(icon: "photo.tv", tint: DTVTheme.settingBlue, title: "电视壁纸", subtitle: "把手机里的图片、视频传到 Aerial 桌面") { EmptyView() }
                }
                .accessibilityIdentifier("settings.tvWallpaper")
                NavigationLink { DTVPlazaView() } label: {
                    DTVSettingRow(icon: "photo.stack", tint: DTVTheme.settingBlue, title: "壁纸广场", subtitle: "大家分享的壁纸，能存到手机，也能传到电视") { EmptyView() }
                }
                .accessibilityIdentifier("settings.tvPlaza")
            }
        }
    }
}
