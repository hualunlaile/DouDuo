# 抖多隐私说明 / Privacy Policy

更新日期：2026-12-24

抖多是一个开源的第三方视频客户端，**与抖音、北京字节跳动科技有限公司没有任何关联**，仅供个人学习使用。

## 平时不收集任何数据

下面「提交问题」和「壁纸广场」两种情况除外：

- 平时抖多不收集、不上传、不出售你的任何个人信息、使用记录或设备信息。
- App 内没有广告 SDK、统计 SDK 或第三方追踪。

## 只有你主动提交问题时才发送

在「设置 → 问题反馈」里点「提交」时，下面这些内容会发到开发者的反馈服务（oneduo.app，内容只有开发者能看到，不公开）：

- 你写的问题描述，和你选的截图 / 视频（视频超过 10MB 先在手机上压缩，压缩时去掉拍摄地点等元数据）；
- 机型、系统版本、抖多版本（页面上已填好、可以改）；
- 打开「附带操作日志」时：App 最近的操作和播放记录（约 1MB），其中的抖音昵称会先在手机上换成代号；不包含账号密码和登录 Cookie。不想发可以关掉这个开关。

提交后手机本机会保存一个编号和查询码，用来在「我的反馈」里查看处理进度。录屏在开发者处理完后 90 天内删除。

## 使用壁纸广场时

- 打开广场时会向 oneduo.app 发送一个本机随机编号（不是硬件号），用来防止重复点赞、限制每天上传数和显示「我上传的」。服务器只保存这个编号和网络地址的加盐哈希，以及上传时的国家 / 地区代码。
- 你提交的壁纸和名字会存到服务器，审核通过后所有人可见。图片、视频上传前会去掉拍摄地点等信息，视频会去掉声音。可以随时在「我上传的」里删除。
- 你分享的抖音链接不经审核直接公开。服务器会访问这条链接，只保存作品链接、标题、尺寸、时长和封面，不保存视频或图片原文件。别人点开时，由对方的手机直接向抖音读取。可以在「我上传的」里删除；被举报下架或正在复核的不能删除。

## 连接电视时

- 查找电视、安装应用、读取电视正在播的内容，都在局域网内由手机直接和电视通信。安装包从 dl.oneduo.app 下载，Aerial 从它的官网下载。
- 电视的连接密钥和授权只保存在本机钥匙串。
- **粘贴抖音链接**：只在你点「粘贴」时读取剪贴板。在「电视壁纸」里粘贴，手机直接访问抖音的公开分享页下载作品，再经局域网传到电视，不登录、不经过我们的服务器；在「壁纸广场」里粘贴，链接会发到我们的服务器并公开。
- **选择照片和视频**：传电视壁纸时，只读取你选中的项目，经局域网直接传到你的电视，不经过我们的服务器。只有你在壁纸广场里点「提交审核」时，选中的那一个才会上传。

## 数据去了哪里

- 你在 App 内登录的抖音账号，登录态（Cookie）只保存在**你手机本机**的系统网页存储里，由抖音网页版直接处理。
- 浏览推荐、点赞、收藏、评论、弹幕、观看记录等请求，都是**从你的手机直接发给抖音**，适用抖音自己的隐私政策：https://www.douyin.com/agreements/?id=6773901168964798477
- 预缓存的视频、浏览进度只保存在本机，可在系统设置里删除 App 清除。

## 国内发布地

- 随作品信息默认显示，优先使用作品已有的地区字段；已展示或懒加载的相邻作品、推荐流后面两条缺失有效国内地区时，向 `aweme.snssdk.com/aweme/v1/feed/` 发送作品 ID 补查，不携带登录 Cookie 或账号凭据。服务方仍能看到正常网络请求的来源 IP。
- 只使用与请求作品 ID 完全匹配的作品 `city` / `region` 字段，不读取作者资料、POI、评论位置，不调用设备定位。它不等同于平台展示的 IP 属地或实时位置；海外及缺失值显示未知。
- 仅在本机缓存作品 ID、地区码、国家码和查询/重试时间，最多 512 条；已知地区 7 天后重新查询，无地区 5 分钟、失败 1 分钟后可重试。推荐换条时替换过期的待预查队列，已经发出的请求会在超时内结束；不记录或缓存该接口返回的完整内容、账号数据或媒体。
- 地区缓存位于 App 的系统 Caches 目录，可被系统回收。

## 权限

- **添加到相册**：仅在你点「保存」时，把视频/图集写入相册。

## 联系

问题或建议请在 GitHub 提 Issue：https://github.com/81199000/DouDuo/issues

---

DouDuo does not collect, store or share personal data in normal use. Only when you tap Submit in Settings → Report a Problem are your description, chosen screenshots/video (location metadata removed), device model, OS and app version, and optionally a recent activity log (Douyin nicknames replaced with placeholders, no credentials) sent to the developer's private feedback service at oneduo.app. Account sign-in and all content requests go directly from your device to Douyin and are governed by Douyin's own privacy policy. TV features talk to your TV directly over the local network. The wallpaper plaza sends a random per-install ID (stored only as a salted hash, along with a salted hash of the network address and a country code); wallpapers you submit are stored on oneduo.app and become public after review, while shared Douyin links become public immediately; you can delete your own, except items taken down or under review. Saved-to-Photos is used only when you tap Save.

Domestic publication regions are displayed by default. Missing metadata for displayed works, lazily mounted neighbours and the next two recommendations is fetched directly from aweme.snssdk.com using the work ID, without login cookies or credentials. Only a bounded local region cache is retained. The service receives the normal network source IP. These work fields are not verified IP attribution or real-time location.
