import AVFoundation
import SwiftUI
import UIKit

struct ParsedPairingQR {
    let host: String
    let tailscaleIP: String
    let deviceName: String
    let port: Int
    let pin: String?
    let useHTTPS: Bool

    static func parse(_ raw: String) -> ParsedPairingQR? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed) else { return nil }

        // Format 1: remotec://pair?host=10.110.163.80&ts=100.115.207.36&port=8765&pin=719303&name=bocuiniao&https=1
        if comps.scheme?.lowercased() == "remotec" {
            let items = comps.queryItems ?? []
            let map = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, String)? in
                guard let v = item.value else { return nil }
                return (item.name.lowercased(), v)
            })
            let host = map["host"] ?? ""
            let ts = map["ts"] ?? ""
            guard !host.isEmpty || !ts.isEmpty else { return nil }
            let port = Int(map["port"] ?? "8765") ?? 8765
            let pin = map["pin"]
            let name = map["name"] ?? (host.isEmpty ? ts : host)
            let https = (map["https"] ?? "1") != "0"
            return ParsedPairingQR(host: host, tailscaleIP: ts, deviceName: name, port: port, pin: pin, useHTTPS: https)
        }

        // Format 2: https://10.110.163.80:8765/?pin=719303
        if let scheme = comps.scheme?.lowercased(), scheme == "https" || scheme == "http",
           let host = comps.host, !host.isEmpty {
            let port = comps.port ?? 8765
            let pin = comps.queryItems?.first(where: { $0.name.lowercased() == "pin" })?.value
            let ts = comps.queryItems?.first(where: { $0.name.lowercased() == "ts" })?.value ?? ""
            return ParsedPairingQR(host: host, tailscaleIP: ts, deviceName: host, port: port, pin: pin, useHTTPS: scheme == "https")
        }

        return nil
    }
}

struct QRScannerSheet: View {
    let onScanned: (ParsedPairingQR) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var torchOn = false
    @State private var cameraError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let err = cameraError {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text(err)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                } else {
                    QRScannerRepresentable(
                        torchOn: $torchOn,
                        onError: { cameraError = $0 },
                        onCode: { code in
                            if let parsed = ParsedPairingQR.parse(code) {
                                UINotificationFeedbackGenerator().notificationOccurred(.success)
                                onScanned(parsed)
                                dismiss()
                            }
                        }
                    )
                    .ignoresSafeArea()

                    // Sleek Cobalt Viewfinder Reticle
                    VStack(spacing: 24) {
                        Spacer()
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [Color(red: 0.024, green: 0.529, blue: 0.996), Color(red: 0.0, green: 0.267, blue: 0.898)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 3.5
                            )
                            .frame(width: 260, height: 260)
                            .shadow(color: Color(red: 0.024, green: 0.529, blue: 0.996).opacity(0.65), radius: 20)

                        Text("对准电脑端 RemoteC 控制台中的二维码\n自动识别 IP、端口与 PIN 并立即连接")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(Color.black.opacity(0.62), in: Capsule())

                        Button {
                            torchOn.toggle()
                        } label: {
                            Label(torchOn ? "关闭手电筒" : "开启手电筒", systemImage: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.subheadline.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 11)
                                .background(torchOn ? Color.blue : Color.black.opacity(0.6), in: Capsule())
                        }
                        Spacer()
                    }
                }
            }
            .navigationTitle("扫码秒连电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    @Binding var torchOn: Bool
    let onError: (String) -> Void
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerVC {
        let vc = QRScannerVC()
        vc.onError = onError
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerVC, context: Context) {
        uiViewController.setTorch(torchOn)
    }
}

private final class QRScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onError: ((String) -> Void)?
    var onCode: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didEmit = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupCapture()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.setupCapture()
                    } else {
                        self?.onError?("请在 iPad「设置 -> RemoteC」中开启相机权限以使用扫码配对。")
                    }
                }
            }
        default:
            onError?("相机权限未开启，请在 iPad 设置中允许 RemoteC 访问相机。")
        }
    }

    private func setupCapture() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onError?("无法打开 iPad 摄像头")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        if let conn = previewLayer?.connection, conn.isVideoOrientationSupported {
            if let orientation = view.window?.windowScene?.interfaceOrientation {
                switch orientation {
                case .landscapeLeft: conn.videoOrientation = .landscapeLeft
                case .landscapeRight: conn.videoOrientation = .landscapeRight
                case .portraitUpsideDown: conn.videoOrientation = .portraitUpsideDown
                default: conn.videoOrientation = .portrait
                }
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setTorch(false)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.session.stopRunning()
        }
    }

    func setTorch(_ on: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        try? device.lockForConfiguration()
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didEmit,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let val = obj.stringValue else { return }
        if ParsedPairingQR.parse(val) != nil {
            didEmit = true
            session.stopRunning()
            onCode?(val)
        }
    }
}
