import SwiftUI
import WebKit

/// App 内原生登录：界面是 App 自己的，背后跑抖音网页的独立登录页
/// （https://www.douyin.com/login_page），手机号 / 验证码 / 二维码都是网页登录组件真发真收：
/// - 「获取验证码」= 网页里的「获取验证码」（它只认 mousedown，不认 click）
/// - 「登录」= 网页里的「登录」
/// - 二维码 = 网页「扫码登录」页的那张图（data:image/png），网页自己会轮询 check_qrconnect；
///   抖音不认相册里的图，只能另一台手机对着屏幕扫
/// 登录态写进 WKWebsiteDataStore.default()，跟签名页共用 cookie；关掉后外层照旧 bridge.reload() 刷新登录态。
/// 网页要人机验证 / 二次验证时，原生界面让位，直接把网页那一层露出来让用户在网页里完成。
struct DYAppLoginScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @StateObject private var page = DYLoginPage()
    @State private var phone = ""
    @State private var code = ""
    @StateObject private var nativeLogin = DYNativeLogin.shared
    @State private var mfaCode = ""
    /// 默认手机号：默认扫码的话一打开就清会话开始轮询二维码
    @State private var mode: Mode = .code
    #if DEBUG
    static var autoCapture: Bool { ProcessInfo.processInfo.environment["DOUDUO_LOGIN_AUTOCAP"] == "1" }
    #else
    static let autoCapture = false
    #endif
    @FocusState private var focus: Field?

    enum Mode { case code, qr }
    static let nativeAvailable = false
    enum Field { case phone, code }

    var body: some View {
        NavigationStack {
            ZStack {
                // 网页一直在下面跑；要人机验证时把它露出来
                DYLoginWebHost(page: page)
                    .opacity(page.needsWeb ? 1 : 0.011)
                    .allowsHitTesting(page.needsWeb)
                    .accessibilityHidden(!page.needsWeb)
                if !page.needsWeb {
                    form
                        .background(Color.ddBackground)
                }
            }
            .navigationTitle(page.needsWeb ? "抖音安全验证" : "登录抖音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.accessibilityIdentifier("douyin.login.close")
                }
                if page.needsWeb {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("回到登录") { page.returnToLogin(); mode = .code }
                            .disabled(page.savingTrust)
                    }
                }
            }
        }
        .onChange(of: page.loggedIn) { _, ok in if ok { dismiss() } }
        .onChange(of: nativeLogin.phase) { _, ph in if ph == .done { dismiss() } }

        // 登录页里换 cookie 是预期内的，登录守护别弹
        .onAppear {
            DYSessionWatch.shared.loginScreenOpen = true
            // 上一次登录成功后状态停在「登录成功」：添加账号再打开时要从头取码
            nativeLogin.reset()
            #if DEBUG
            // 抓包：只在 DRYRUN 下自动点，避免真发短信
            if Self.autoCapture, ProcessInfo.processInfo.environment["DOUDUO_LOGIN_DRYRUN"] == "1" {
                let fake = "13800138000"
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { page.sendCode(phone: fake) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { page.login(phone: fake, code: "123456") }
            }
            #endif
        }
        .onDisappear { DYSessionWatch.shared.loginScreenOpen = false }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("登录方式", selection: $mode) {
                    Text("验证码登录").tag(Mode.code)
                    Text("扫码登录").tag(Mode.qr)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("douyin.login.mode")

                if mode == .qr { qrForm } else { codeForm }

                if page.savingTrust {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("登录成功，正在保存登录信息…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("douyin.login.savingTrust")
                }
                if let msg = page.message {
                    Text(msg).font(.footnote).foregroundStyle(theme.status.danger.color(for: scheme))
                        .accessibilityIdentifier("douyin.login.message")
                }
                Text("登录走的是抖音网页版自己的登录，账号密码不经过本 App。登录即代表同意抖音《用户协议》和《隐私政策》。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: mode) { _, m in
            // 切到手机号：扫码轮询停掉（两套登录会话不能同时进行）；切回扫码重新取码
            // （手机号的会话准备放到点「获取验证码」时再做：只是切过来看一眼不该清掉现有登录）
            nativeLogin.cancel()
            if m == .qr { page.showQR() } else { page.showCodeTab() }
        }
    }

    private var codeForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("+86").foregroundStyle(.secondary)
                TextField("手机号", text: $phone)
                    .keyboardType(.numberPad).textContentType(.telephoneNumber)
                    .focused($focus, equals: .phone)
                    .accessibilityIdentifier("douyin.login.phone")
            }
            .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: WuWeiDesign.Spacing.md))

            HStack(spacing: 10) {
                TextField("验证码", text: $code)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .focused($focus, equals: .code)
                    .accessibilityIdentifier("douyin.login.code")
                Button(smsCountdown > 0 ? "\(smsCountdown)s 后重发" : "获取验证码") {
                    focus = .code
                    if Self.nativeAvailable { Task { await nativeLogin.sendSmsCode(phone: digits(phone)) } }
                    else { page.sendCode(phone: digits(phone)) }
                }
                .disabled(digits(phone).count != 11 || smsCountdown > 0 || smsBusy)
                .accessibilityIdentifier("douyin.login.sendcode")
            }
            .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: WuWeiDesign.Spacing.md))

            if Self.nativeAvailable {
                if !nativeLogin.smsHint.isEmpty, nativeLogin.smsError.isEmpty {
                    Text(nativeLogin.smsHint).font(.footnote).foregroundStyle(.secondary)
                }
                if !nativeLogin.smsError.isEmpty {
                    Text(nativeLogin.smsError).font(.footnote).foregroundStyle(theme.status.danger.color(for: scheme))
                        .accessibilityIdentifier("douyin.login.native.sms.error")
                }
            }

            Button {
                focus = nil
                if Self.nativeAvailable { Task { await nativeLogin.smsLogin(phone: digits(phone), code: digits(code)) } }
                else { page.login(phone: digits(phone), code: digits(code)) }
            } label: {
                Group { if smsBusy { ProgressView() } else { Text("登录").bold() } }
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(digits(phone).count != 11 || digits(code).count < 4 || smsBusy)
            .accessibilityIdentifier("douyin.login.submit")
        }
    }

    /// 原生包手机号登录走 App 自己的 passport 请求（跟原生扫码同一套密钥绑定）；正式包仍驱动网页
    private var smsCountdown: Int { Self.nativeAvailable ? nativeLogin.smsCooldown : page.countdown }
    private var smsBusy: Bool { Self.nativeAvailable ? nativeLogin.smsBusy : page.busy }

    private var qrForm: some View {
        VStack(spacing: 14) {
            if let img = page.qr {
                Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                    .frame(width: 240, height: 240)
                    .padding(10).background(Color.white, in: RoundedRectangle(cornerRadius: WuWeiDesign.Spacing.lg))
                    .accessibilityIdentifier("douyin.login.qr")
                Text(page.qrStatus ?? "用另一台手机扫码登录")
                    .font(.headline).multilineTextAlignment(.center)
                    .accessibilityIdentifier("douyin.login.qr.status")
                Text("拿另一台已登录抖音的手机 → 打开抖音 App → 左上角「扫一扫」→ 对准这块屏幕上的二维码 → 在那台手机上确认登录")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .accessibilityIdentifier("douyin.login.qr.hint")
                Button("刷新二维码", systemImage: "arrow.clockwise") { page.showQR(refresh: true) }
                    .buttonStyle(.bordered)
            } else {
                ProgressView("正在取二维码…").frame(height: 240)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// 原生扫码：App 自己向抖音要二维码、自己轮询，不经过网页（登录后写接口用 App 自生成的密钥签名）
    private var nativeForm: some View {
        VStack(spacing: 14) {
            switch nativeLogin.phase {
            case .done:
                Label("登录成功", systemImage: "checkmark.circle.fill").font(.headline)
            case .failed(let why):
                Text(why).font(.footnote).foregroundStyle(theme.status.danger.color(for: scheme))
                Button("重试", systemImage: "arrow.clockwise") { Task { await nativeLogin.start() } }
                    .buttonStyle(.bordered)
            case .idle:
                ProgressView("正在准备…").frame(height: 240)
            case .loading:
                ProgressView("正在取二维码…").frame(height: 240)
            case .mfa:
                VStack(alignment: .leading, spacing: 12) {
                    Text("需要短信安全验证").font(.headline)
                    Text(nativeLogin.mfaHint).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("douyin.login.mfa.hint")
                    HStack(spacing: 10) {
                        TextField("短信验证码", text: $mfaCode)
                            .keyboardType(.numberPad).textContentType(.oneTimeCode)
                            .accessibilityIdentifier("douyin.login.mfa.code")
                        Button(nativeLogin.mfaCooldown > 0 ? "\(nativeLogin.mfaCooldown)s 后重发" : "重新发送") {
                            Task { await nativeLogin.sendMfaCode() }
                        }
                        .disabled(nativeLogin.mfaCooldown > 0 || nativeLogin.mfaBusy)
                        .accessibilityIdentifier("douyin.login.mfa.resend")
                    }
                    .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: WuWeiDesign.Spacing.md))
                    if !nativeLogin.mfaError.isEmpty {
                        Text(nativeLogin.mfaError).font(.footnote).foregroundStyle(theme.status.danger.color(for: scheme))
                            .accessibilityIdentifier("douyin.login.mfa.error")
                    }
                    Button {
                        Task { await nativeLogin.submitMfaCode(mfaCode) }
                    } label: {
                        Group { if nativeLogin.mfaBusy { ProgressView() } else { Text("确认验证").bold() } }
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(mfaCode.filter(\.isNumber).count < 4 || nativeLogin.mfaBusy)
                    .accessibilityIdentifier("douyin.login.mfa.submit")
                }
            case .waiting, .scanned:
                if let d = nativeLogin.qrImage, let img = UIImage(data: d) {
                    Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 240, height: 240)
                        .padding(10).background(Color.white, in: RoundedRectangle(cornerRadius: WuWeiDesign.Spacing.lg))
                        .accessibilityIdentifier("douyin.login.native.qr")
                }
                Text(nativeLogin.phase == .scanned ? "已扫码，正在登录…" : "用另一台手机扫码登录")
                    .font(.headline)
                    .accessibilityIdentifier("douyin.login.native.status")
            }
            Text("拿另一台已登录抖音的手机，打开抖音 App 左上角「扫一扫」，对准这块屏幕上的二维码，在那台手机上确认。二维码过期会自动换新。")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .task { if nativeLogin.phase == .idle { await nativeLogin.start() } }
    }

    private func digits(_ s: String) -> String { s.filter(\.isNumber) }
}

/// 登录态只看共享 cookie 里有没有未过期、非空墓碑的 sessionid / sessionid_ss：不依赖签名页有没有加载好
enum DYLoginState {
    private static func isValidValue(_ v: String) -> Bool {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && t.lowercased() != "deleted" && t.lowercased() != "null"
    }

    @MainActor static func sessionValue() async -> String? {
        let now = Date()
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies().filter { c in
            c.domain.hasSuffix("douyin.com")
                && isValidValue(c.value)
                && (c.expiresDate == nil || c.expiresDate! > now)
        }
        return cookies.first { $0.name == "sessionid" }?.value
            ?? cookies.first { $0.name == "sessionid_ss" }?.value
    }
    @MainActor static func hasSession() async -> Bool { await sessionValue() != nil }
}

/// 抖音登录页的驱动：只做「替用户点网页上的按钮」，不自己调登录接口
@MainActor
final class DYLoginPage: NSObject, ObservableObject, WKNavigationDelegate {
    static let url = URL(string: "https://www.douyin.com/login_page?service=https%3A%2F%2Fwww.douyin.com")!

    @Published var qr: UIImage?
    @Published var qrStatus: String?
    @Published var message: String?
    @Published var busy = false
    @Published var countdown = 0
    @Published var loggedIn = false
    /// 已登录、正在等网页的「保存登录信息」弹框
    @Published var savingTrust = false
    /// 网页弹了人机验证 / 二次验证：把网页那层露出来
    @Published var needsWeb = false

    private var loginClickedAt: Date?
    /// 打开登录页时已有的 sessionid。抖音那边过期的旧 cookie 不会自己消失——
    /// 只看「有没有」会把它当成已登录、登录页一打开就自己关掉。
    /// 所以只认「换了一个新的 sessionid」才是这次登录成功。
    private var baseline: String??

    let web: WKWebView
    private var poll: Timer?
    private var ready = false
    private var pending: [String] = []
    private var pageGeneration = 0

    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()   // 跟签名页 / 网页版共用登录态
        DYTrustLogin.install(in: cfg)       // 登录成功后的「是否保存登录信息？」默认点「保存」
        DYLogoutBlock.install(in: cfg)      // 登录后跳转期间不许页面脚本反向触发登出
        DYKeyStateProbe.install(in: cfg, tag: "login")
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 760), configuration: cfg)
        web.customUserAgent = DouyinWeb.userAgent
        super.init()
        web.navigationDelegate = self
        #if DEBUG
        // 诊断（不拦截）：登录页发出的 passport 请求和抖音的回包写进日志（手机号掩码、验证码/票据不记）。
        web.configuration.userContentController.addUserScript(WKUserScript(source: #"""
        (() => {
          const hit = u => /passport\/web\/(send_code|sms_login|user\/login|validate_code)/.test(String(u));
          const red = s => String(s || '').replace(/1[3-9]\d{9}/g, '<phone>').replace(/("(ticket|verify_ticket|mobile|code)":")[^"]+/g, '$1<r>').slice(0, 260);
          const push = m => { window.__ddNet = (window.__ddNet || []).concat([m]).slice(-20); };
          const oo = XMLHttpRequest.prototype.open, os = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.open = function (m, u) { this.__du = String(u); return oo.apply(this, arguments); };
          XMLHttpRequest.prototype.send = function () {
            if (hit(this.__du)) {
              const path = this.__du.split('?')[0].replace(/^https?:\/\/[^/]+/, '');
              push('req ' + path);
              this.addEventListener('loadend', () => push('resp ' + path + ' http=' + this.status + ' ' + red(this.responseText)));
            }
            return os.apply(this, arguments);
          };
          const of = window.fetch;
          window.fetch = function (u) {
            const url = String(u && u.url || u);
            if (!hit(url)) return of.apply(this, arguments);
            const path = url.split('?')[0].replace(/^https?:\/\/[^/]+/, '');
            push('req(fetch) ' + path);
            return of.apply(this, arguments).then(r => { r.clone().text().then(t => push('resp ' + path + ' http=' + r.status + ' ' + red(t))); return r; },
                                                   e => { push('err ' + path + ' ' + e); throw e; });
          };
        })();
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // 测试用：拦下发码 / 登录请求不真发（DOUDUO_LOGIN_DRYRUN=1），只记录网页确实发起了它
        if ProcessInfo.processInfo.environment["DOUDUO_LOGIN_DRYRUN"] == "1" {
            web.configuration.userContentController.addUserScript(WKUserScript(source: #"""
            (() => {
              const block = u => /passport\/web\/(send_code|sms_login|user\/login)/.test(String(u));
              const oo = XMLHttpRequest.prototype.open, os = XMLHttpRequest.prototype.send, oh = XMLHttpRequest.prototype.setRequestHeader;
              XMLHttpRequest.prototype.open = function (m, u) { this.__u = String(u); this.__h = {}; return oo.apply(this, arguments); };
              XMLHttpRequest.prototype.setRequestHeader = function (k, v) { (this.__h = this.__h || {})[k] = v; return oh.apply(this, arguments); };
              XMLHttpRequest.prototype.send = function (reqBody) {
                if (block(this.__u)) {
                  window.__ddDry = (window.__ddDry || []).concat(this.__u.split('?')[0]);
                  // 抓包：整条请求（URL 全参数 + 头 + 表单）交给原生写日志，用来对齐原生手机号登录的字段
                  window.__ddCap = (window.__ddCap || []).concat([JSON.stringify({url: this.__u, headers: this.__h || {}, body: String(reqBody || ''), cookie: document.cookie})]);
                  // 登录请求：照真机那样网页跳走（/jingxuan），但没有 sessionid —— 验证 App 跳走后还能给反馈
                  if (!/send_code/.test(this.__u)) { setTimeout(() => { location.href = 'https://www.douyin.com/jingxuan'; }, 2600); return; }
                  // 假装抖音回了「已发送」：让网页照真实流程往下走（倒计时 / 登录后续），但请求没出本机
                  const x = this, body = JSON.stringify({message: 'success', data: {}, error_code: 0});
                  Object.defineProperty(x, 'readyState', {value: 4}); Object.defineProperty(x, 'status', {value: 200});
                  Object.defineProperty(x, 'responseText', {value: body}); Object.defineProperty(x, 'response', {value: body});
                  setTimeout(() => { x.onreadystatechange && x.onreadystatechange(); x.onload && x.onload(); x.dispatchEvent(new Event('load')); x.dispatchEvent(new Event('loadend')); }, 50);
                  return;
                }
                return os.apply(this, arguments);
              };
              const of = window.fetch;
              window.fetch = function (u, init) {
                if (block(u && u.url || u)) {
                  window.__ddDry = (window.__ddDry || []).concat(String(u && u.url || u).replace(/\?.*/, ''));
                  window.__ddCap = (window.__ddCap || []).concat([JSON.stringify({url: String(u && u.url || u), headers: (init && init.headers) || {}, body: String((init && init.body) || ''), cookie: document.cookie, via: 'fetch'})]);
                  return new Promise(() => {});
                }
                return of.apply(this, arguments);
              };
            })();
            """#, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            web.configuration.userContentController.add(DYLoginCapture(), name: "ddLoginCap")
        }
        #endif
        Task { @MainActor in
            #if DEBUG
            // 测试：造一个过期的旧 sessionid
            if ProcessInfo.processInfo.environment["DOUDUO_STALE_SESSION"] == "1", await DYLoginState.sessionValue() == nil,
               let c = HTTPCookie(properties: [.domain: ".douyin.com", .path: "/", .name: "sessionid", .value: "stale0000",
                                               .expires: Date().addingTimeInterval(86400)]) {
                await WKWebsiteDataStore.default().httpCookieStore.setCookie(c)
            }
            #endif
            let v = await DYLoginState.sessionValue()
            self.baseline = .some(v)
            DYLiveModel.log("DDAPPLOGIN baseline sessionid=\(v == nil ? "none" : "old")")
        }
        web.load(URLRequest(url: Self.url))
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    deinit { poll?.invalidate() }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = webView.url?.path.hasPrefix("/login_page") == true
        DYLiveModel.log("DDAPPLOGIN page \(webView.url?.path ?? "-") ready=\(ready)")
        if ready { let p = pending; pending = []; p.forEach { run($0) } }
        // 网页登录成功会跳回 service（/jingxuan 等）：以前这里 ready=false 后轮询就停了，成功没人发现
        else { Task { await confirmLogin() } }
    }

    func sendCode(phone: String) {
        message = nil
        run(Self.js(fillPhone: phone) + #"""
        const send = find(/获取验证码|重新发送/);
        if (!send) return 'no-send';
        const r = send.getBoundingClientRect();
        send.dispatchEvent(new MouseEvent('mousedown', {bubbles: true, cancelable: true, view: window, clientX: r.x + 4, clientY: r.y + 4, button: 0}));
        return 'sent';
        """#, tag: "send")
    }

    func login(phone: String, code: String) {
        message = nil
        // 网页已经跳走（多半已登录）：不再往登录页塞点击，直接核对登录态
        guard ready else {
            message = "登录页面正在加载，请稍后再试"
            Task { await confirmLogin() }
            return
        }
        busy = true
        run(Self.js(fillPhone: phone) + #"""
        const ci = [...document.querySelectorAll('input')].find(i => /验证码/.test(i.placeholder || ''));
        if (!ci) return 'no-code-input';
        set(ci, "\#(code)");
        await new Promise(r => setTimeout(r, 300));
        const btn = [...document.querySelectorAll('div,button')].find(e => e.childElementCount === 0 && vis(e) && (e.innerText || '').trim() === '登录');
        if (!btn) return 'no-login';
        btn.click();
        return 'clicked';
        """#, tag: "login")
        loginClickedAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.busy = false }
    }

    func showCodeTab() { run(Self.base + "const t = find(/^验证码登录$/); if (t) t.click(); return 'tab';", tag: "tab") }

    func returnToLogin() {
        pageGeneration += 1
        ready = false
        pending.removeAll()
        loginClickedAt = nil
        qr = nil; lastQR = nil; qrStatus = nil
        message = nil; busy = false; needsWeb = false
        web.load(URLRequest(url: Self.url))
    }

    func showQR(refresh: Bool = false) {
        loginClickedAt = nil
        if refresh { qr = nil; qrStatus = nil }
        run(Self.base + #"""
        const t = find(/^扫码登录$/); if (t) t.click();
        const again = find(/刷新|重新获取|点击刷新/); if (again) again.click();
        return 'qr';
        """#, tag: "qr")
    }

    /// 每秒读一次：登录态、二维码、倒计时、网页提示、有没有弹验证
    private func tick() {
        guard !loggedIn else { return }
        // 不管网页在哪一页，出现了新的 sessionid 就是登录成功
        Task { if await self.hasNewSession() { await self.confirmLogin() } }
        guard ready else { return }
        let generation = pageGeneration
        web.callAsyncJavaScript(Self.base + #"""
        const qrs = [...document.querySelectorAll('img')].filter(i => String(i.src).startsWith('data:image/png') && i.naturalWidth >= 100);
        const qrImg = qrs.filter(vis).pop() || qrs[0];
        const leaf = [...document.querySelectorAll('*')].filter(e => e.childElementCount === 0 && vis(e) && e.innerText && e.innerText.trim().length < 40).map(e => e.innerText.trim());
        const cd = leaf.map(t => (t.match(/^(\d+)s后重新发送$/) || [])[1]).find(Boolean);
        const tip = leaf.find(t => /错误|有误|频繁|失败|过期|不正确|格式|稍后|上限|异常|风险/.test(t));
        const qrTip = leaf.find(t => /扫码成功|已扫码|确认登录|已失效|二维码已过期|刷新/.test(t));
        const frames = [...document.querySelectorAll('iframe')].filter(f => { const r = f.getBoundingClientRect(); return r.width > 200 && r.height > 150; }).length;
        // 二次验证沿用网站当前页面，不切换到普通扫码登录。
        const verify = frames > 0 || leaf.some(t => /安全验证|身份验证|拖动|滑块|请完成验证|使用原设备扫码|选择其他验证方式|扫码验证|扫码确认|扫一扫验证/.test(t));
        const scanPrompt = leaf.some(t => /请使用抖音.*扫|抖音App扫码/.test(t));
        return JSON.stringify({
          path: location.pathname,
          qr: qrImg ? qrImg.src : null, cd: cd ? Number(cd) : 0, tip: tip || null, qrTip: qrTip || null, verify,
          dry: window.__ddDry || [], scanPrompt, cap: (window.__ddCap || []).splice(0), net: (window.__ddNet || []).splice(0),
          toast: leaf.filter(t => /验证码|频繁|失败|错误|稍后|风险|异常|上限|安全/.test(t)).slice(0, 4).join('|'),
          seen: leaf.slice(0, 60).join('|'),
          boxes: [...document.querySelectorAll('img,canvas,iframe')].filter(e => { const r = e.getBoundingClientRect(); return r.width > 100 && r.height > 100; })
                   .map(e => e.tagName + ':' + Math.round(e.getBoundingClientRect().width) + 'x' + Math.round(e.getBoundingClientRect().height) + ':' + String(e.src || '').slice(0, 40)).join(',')
        });
        """#, arguments: [:], in: nil, in: .page) { [weak self] r in
            guard let self, generation == self.pageGeneration, case .success(let v) = r, let s = v as? String,
                  let d = s.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            self.apply(j)
        }
    }

    private func apply(_ j: [String: Any]) {
        let path = j["path"] as? String ?? ""
        // 网页跳走了登录页（登录成功会回 service）：去核对是不是换了新 sessionid。
        // 不再看网页里 document.cookie 有没有 sessionid——过期的旧 cookie 也在，会误判成功、把登录页关掉
        if !path.isEmpty && !path.hasPrefix("/login_page") {
            Task { await self.confirmLogin() }
            return
        }
        #if DEBUG
        if let dry = j["dry"] as? [String], dry.count != lastDry { lastDry = dry.count; DYLiveModel.log("DDAPPLOGIN dry " + dry.joined(separator: ",")) }
        for n in (j["net"] as? [Any]) ?? [] { DYLiveModel.log("DDAPPLOGIN net \(n)") }
        if let t = j["toast"] as? String, !t.isEmpty, t != lastToast { lastToast = t; DYLiveModel.log("DDAPPLOGIN text \(t)") }
        if let caps = j["cap"] as? [Any], !caps.isEmpty {
            for c in caps { DYLoginCapture.write((c as? String) ?? String(describing: c)) }
        }
        #endif
        if loginClickedAt != nil, let seen = j["seen"] as? String {
            let snap = seen + " ## " + (j["boxes"] as? String ?? "")
            if snap != lastSeen { lastSeen = snap; DYLiveModel.log("DDAPPLOGIN after-login path=\(path) " + String(snap.prefix(900))) }
        }
        countdown = j["cd"] as? Int ?? 0
        if let t = j["tip"] as? String, t != message {
            Task {
                if await self.hasNewSession() { await self.confirmLogin() }
                else { self.message = t; self.busy = false; DYLiveModel.log("DDAPPLOGIN tip " + t) }
            }
        }
        qrStatus = j["qrTip"] as? String
        let needsScanAfterSubmit = loginClickedAt != nil && (j["scanPrompt"] as? Bool) == true
        if !needsWeb, (j["verify"] as? Bool) == true || needsScanAfterSubmit { needsWeb = true; busy = false }
        if let src = j["qr"] as? String, src != lastQR,
           let b64 = src.split(separator: ",").last, let data = Data(base64Encoded: String(b64)),
           let img = UIImage(data: data) {
            lastQR = src
            qr = img
        }
    }
    private var lastQR: String?
    private var lastDry = 0
    private var lastToast = ""
    private var lastSeen = ""

    /// cookie 里真有 sessionid 才算登录成功（网页跳转不一定代表登录了）
    /// 轮询和网页跳转会同时触发确认：同一时间只跑一份（以前两份并发，日志里确认/保存各记两遍）
    private var confirming = false
    private func confirmLogin() async {
        guard !loggedIn, !savingTrust, !confirming else { return }
        confirming = true
        defer { confirming = false }
        var ok = await hasNewSession()
        // 网页跳走时 cookie 可能晚一点才写进来：再等几轮
        if !ok, web.url?.path.hasPrefix("/login_page") != true {
            for _ in 0..<3 where !ok { try? await Task.sleep(for: .seconds(1)); ok = await hasNewSession() }
        }
        guard !loggedIn else { return }
        DYLiveModel.log("DDAPPLOGIN confirm newSession=\(ok) path=\(web.url?.path ?? "-")")
        if ok {
            poll?.invalidate()
            // 别马上关：登录成功后网页会弹「是否保存登录信息？（5）」，等脚本点完「保存」再关（最多 7 秒）
            message = nil; busy = true; savingTrust = true
            let clicked = await DYTrustLogin.waitClicked(in: web, seconds: 7)
            DYLiveModel.log("DDTRUST login-page clicked=\(clicked) path=\(web.url?.path ?? "-")")
            // 网页登录成功：之前原生扫码留下的会话必须作废，后续请求才会按这次网页登录的 cookie / 签名走。
            // ⚠️ 原生扫码成功也会把 cookie 灌进网页（pushToWebKit），这里的隐藏登录页随即看到「新 sessionid」——
            // 那是原生会话本身，不能删：sessionid 跟罐里的一致就跳过
            let webSession = await DYLoginState.sessionValue()
            if webSession == nil || webSession != DYCookieJar.shared.value("sessionid") {
                DYCookieJar.dropNativeSession(reason: "web-login")
            }
            // 先落盘再关弹窗：同步把本页的登录 Cookie（含 Session Cookie 持久化补齐）与 security-sdk 密钥落盘，
            // 彻底消除 dismiss() → bridge.reload() 竞态及登录后立即杀进程丢登录问题。
            _ = await DYAccountStore.shared.savePendingLoginSnapshot(from: self.web)
            DYAccountStore.shared.markLoginCompleted()
            DYAccountStore.sessionDidChange()
            savingTrust = false; busy = false; loggedIn = true
            // 随后异步拉取个人资料把待绑定快照晋升为具名账号（给 reload 留出 2 次重试窗口，失败也不丢会话）
            Task { @MainActor in
                for delay in [0.6, 3.0] {
                    try? await Task.sleep(for: .seconds(delay))
                    if let me = try? await DouyinBridge.primary?.selfProfile() {
                        await DYAccountStore.shared.remember(me)
                        return
                    }
                }
                DYLiveModel.log("DDAPPLOGIN remember deferred: profile unavailable (pending snapshot persisted)")
            }
        }
        else if web.url?.path.hasPrefix("/login_page") != true {
            // 跳走了但没登录上：回登录页，告诉用户再试
            busy = false
            message = "没登录上，请重新获取验证码再试"
            web.load(URLRequest(url: Self.url))
        }
    }

    private func hasNewSession() async -> Bool {
        let now = await DYLoginState.sessionValue()
        guard case .some(let base) = baseline else { return false }   // 还没记下打开时的值
        return now != nil && now != base
    }

    private func run(_ js: String, tag: String = "") {
        guard ready else { pending.append(js); return }
        web.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { r in
            if case .success(let v) = r { DYLiveModel.log("DDAPPLOGIN \(tag) -> \(String(describing: v ?? "nil"))") }
            if case .failure(let e) = r { DYLiveModel.log("DDAPPLOGIN \(tag) err \(e.localizedDescription)") }
        }
    }

    private static let base = #"""
    const vis = e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
    const find = re => [...document.querySelectorAll('span,div,a,p,button')].find(e => e.childElementCount === 0 && vis(e) && re.test((e.innerText || '').trim()));
    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
    const set = (i, v) => { i.focus(); setter.call(i, v); i.dispatchEvent(new Event('input', {bubbles: true})); i.dispatchEvent(new Event('change', {bubbles: true})); };

    """#

    private static func js(fillPhone phone: String) -> String {
        base + """
        { const t = find(/^验证码登录$/); if (t) t.click(); }
        await new Promise(r => setTimeout(r, 200));
        const pi = [...document.querySelectorAll('input')].find(i => /手机号/.test(i.placeholder || ''));
        if (!pi) return 'no-phone-input';
        if (pi.value.replace(/\\s/g, '') !== '\(phone)') { set(pi, '\(phone)'); await new Promise(r => setTimeout(r, 300)); }

        """
    }
}

#if DEBUG
/// DOUDUO_LOGIN_DRYRUN 抓包：网页登录组件发出的 send_code / sms_login 请求原样写 Documents/ddlogincap.txt
/// （只在本机、只在 DEBUG；手机号按掩码写，验证码字段本来就是网页 XOR 过的，再按长度截短）
final class DYLoginCapture: NSObject, WKScriptMessageHandler {
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        if let s = m.body as? String { Self.write(s) }
    }
    static func write(_ s: String) {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddlogincap.txt")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: u) }
        DYLiveModel.log("DDAPPLOGIN cap len=\(s.count)")
    }
}
#endif

/// 把登录页的 WKWebView 放进界面（隐身时也得在窗口里，网页计时器和渲染才正常跑）
private struct DYLoginWebHost: UIViewRepresentable {
    let page: DYLoginPage
    func makeUIView(context: Context) -> WKWebView { page.web }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
