// 「安装到电视 / 电视桌面 / 电视壁纸 / 壁纸广场」共用的小组件：配色、设置行、钥匙串、常亮、下载进度、扫码。
// 这一组 DTV* 文件移植自姊妹项目 GuoDuo（GPL-3.0），配色、文案、存储位置由各 App 的 DTVApp.swift 提供。
import SwiftUI
import AVFoundation
import Security

/// 设置行：29pt 渐变圆角图标块 + 标题 / 小字说明 + 右侧控件。两个 App 的设置页都用它
struct DTVSettingRow<Trailing: View>: View {
    let icon: String
    let tint: Color
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).foregroundStyle(DTVTheme.textPrimary).layoutPriority(1)
                if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(DTVTheme.textSecondary) }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.vertical, 2)
    }
}

/// 传文件、装应用期间别让手机锁屏（iOS 一退后台连接就断），按用途登记
@MainActor enum DTVScreenAwake {
    static func set(_ key: String, _ on: Bool) { DTVApp.keepAwake(key, on) }
}

/// ADB 身份、Aerial 地址、广场匿名标识：只存本机钥匙串
enum DTVKeychain {
    private static let service = DTVApp.keychainService

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    /// 命令行自测（无 bundle id、未签名）时钥匙串写入会阻塞等授权：改用内存。
    private nonisolated(unsafe) static var memory: [String: String] = [:]
    private static var useMemory: Bool { Bundle.main.bundleIdentifier == nil }

    static func get(_ key: String) -> String? {
        if useMemory { return memory[key] }
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String) {
        if useMemory { memory[key] = value; return }
        let data = Data(value.utf8)
        let update = [kSecValueData as String: data]
        if SecItemUpdate(query(key) as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            var q = query(key)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    static func delete(_ key: String) {
        if useMemory { memory[key] = nil; return }
        SecItemDelete(query(key) as CFDictionary)
    }
}

final class DTVProgressWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: (Double) -> Void
    private var observation: NSKeyValueObservation?
    private var last = Date.distantPast
    init(_ report: @escaping (Double) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            guard let self, Date().timeIntervalSince(self.last) > 0.15 else { return }
            self.last = Date()
            self.report(p.fractionCompleted)
        }
    }
}

// MARK: - 扫码

struct DTVQRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerVC { let v = ScannerVC(); v.onCode = onCode; return v }
    func updateUIViewController(_ vc: ScannerVC, context: Context) {}

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            let hint = UILabel()
            hint.text = "对准电视上的二维码"
            hint.textColor = .white; hint.font = .preferredFont(forTextStyle: .headline)
            hint.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(hint)
            NSLayoutConstraint.activate([hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                         hint.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -40)])
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.setup() : (hint.text = "没有相机权限：系统设置 → \(DTVApp.name) → 相机") }
            }
        }

        private func setup() {
            guard let cam = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: cam),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            guard session.canAddOutput(out) else { return }
            session.addOutput(out)
            out.setMetadataObjectsDelegate(self, queue: .main)
            out.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.frame = view.bounds; layer.videoGravity = .resizeAspectFill
            view.layer.insertSublayer(layer, at: 0)
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            DispatchQueue.global().async { self.session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objs: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let s = (objs.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            done = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            onCode?(s)
        }
    }
}
