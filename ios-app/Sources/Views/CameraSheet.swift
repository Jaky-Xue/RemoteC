import SwiftUI
import UIKit

/// Live PC Webcam stream viewer over /ws/camera with mirror, camera switch, snapshot share, and PC camera app launcher.
final class CameraStreamController: ObservableObject {
    @Published var currentImage: UIImage?
    @Published var devices: [CameraDeviceItem] = []
    @Published var selectedDevice: String = ""
    @Published var statusText = "正在连接电脑摄像头..."
    @Published var fps: Int = 0
    @Published var isStreaming = false
    @Published var errorText: String?

    private var api: RemoteAPIClient?
    private var wsTask: URLSessionWebSocketTask?
    private var frameCount = 0
    private var statsTimer: Timer?
    private var stopped = true

    func start(connection: ActiveConnection) {
        let client = RemoteAPIClient(connection: connection)
        self.api = client
        stopped = false
        errorText = nil
        statusText = "正在检测摄像头设备..."

        Task {
            do {
                let list = try await client.listCameras()
                await MainActor.run {
                    self.devices = list
                    if self.selectedDevice.isEmpty, let first = list.first {
                        self.selectedDevice = first.name
                    }
                    self.connectStream(device: self.selectedDevice)
                }
            } catch {
                await MainActor.run {
                    self.connectStream(device: "")
                }
            }
        }
    }

    func switchDevice(_ name: String) {
        selectedDevice = name
        connectStream(device: name)
    }

    private func connectStream(device: String) {
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        errorText = nil
        statusText = "正在开启画面..."
        guard let api else { return }

        var query: [URLQueryItem] = []
        if !device.isEmpty {
            query.append(URLQueryItem(name: "device", value: device))
        }
        guard let task = api.makeWebSocket(path: "/ws/camera", queryItems: query) else { return }
        wsTask = task
        task.resume()
        isStreaming = true

        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let c = self.frameCount
            self.frameCount = 0
            DispatchQueue.main.async { self.fps = c }
        }
        receiveLoop()
    }

    func stop() {
        stopped = true
        statsTimer?.invalidate()
        statsTimer = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        isStreaming = false
    }

    private func receiveLoop() {
        wsTask?.receive { [weak self] result in
            guard let self, !self.stopped else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .data(let jpegData):
                    if let img = UIImage(data: jpegData) {
                        self.frameCount += 1
                        DispatchQueue.main.async {
                            self.currentImage = img
                            self.statusText = "实时预览中"
                        }
                    }
                case .string(let text):
                    if let d = text.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let t = obj["type"] as? String {
                        if t == "camera_error" {
                            let m = (obj["message"] as? String) ?? "无法打开电脑摄像头"
                            DispatchQueue.main.async {
                                self.errorText = m
                                self.isStreaming = false
                            }
                            return
                        }
                    }
                @unknown default:
                    break
                }
                self.receiveLoop()
            case .failure(let err):
                DispatchQueue.main.async {
                    if !self.stopped {
                        self.errorText = "摄像头连接中断：\(err.localizedDescription)"
                        self.isStreaming = false
                    }
                }
            }
        }
    }
}

struct CameraSheet: View {
    let connection: ActiveConnection
    let onToast: (String) -> Void

    @StateObject private var cam = CameraStreamController()
    @State private var mirrored = false
    @State private var shareItem: IdentifiableImage?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.025, green: 0.038, blue: 0.075).ignoresSafeArea()

                VStack(spacing: 16) {
                    // Live Video Preview Frame
                    ZStack {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color.black)

                        if let img = cam.currentImage {
                            Image(uiImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .scaleEffect(x: mirrored ? -1 : 1, y: 1)
                                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        } else if let err = cam.errorText {
                            VStack(spacing: 12) {
                                Image(systemName: "video.slash.fill")
                                    .font(.system(size: 42))
                                    .foregroundStyle(.red.opacity(0.85))
                                Text(err)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.82))
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)
                                Button("重试连接") {
                                    cam.start(connection: connection)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        } else {
                            VStack(spacing: 12) {
                                ProgressView().tint(.white).scaleEffect(1.2)
                                Text(cam.statusText)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        // Live pill overlay
                        VStack {
                            HStack {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(cam.currentImage != nil ? Color.green : Color.orange)
                                        .frame(width: 8, height: 8)
                                    Text(cam.currentImage != nil ? "LIVE · \(cam.fps) FPS" : cam.statusText)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.black.opacity(0.65), in: Capsule())
                                Spacer()
                            }
                            .padding(14)
                            Spacer()
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Controls row
                    HStack(spacing: 10) {
                        if cam.devices.count > 1 {
                            Menu {
                                ForEach(cam.devices) { dev in
                                    Button(dev.name) { cam.switchDevice(dev.name) }
                                }
                            } label: {
                                Label("切换镜头", systemImage: "arrow.triangle.2.circlepath.camera.fill")
                                    .font(.subheadline.bold())
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                                    .foregroundStyle(.white)
                            }
                        }

                        Button {
                            mirrored.toggle()
                        } label: {
                            Label(mirrored ? "已镜像" : "镜像翻转", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right.fill")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(mirrored ? Color.blue : Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                        }

                        Button {
                            if let img = cam.currentImage {
                                shareItem = IdentifiableImage(image: img)
                            }
                        } label: {
                            Label("保存抓拍", systemImage: "camera.shutter.button.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    LinearGradient(colors: [Color(red: 0.024, green: 0.529, blue: 0.996), Color(red: 0.0, green: 0.267, blue: 0.898)], startPoint: .leading, endPoint: .trailing),
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .foregroundStyle(.white)
                        }
                        .disabled(cam.currentImage == nil)

                        Button {
                            Task {
                                let api = RemoteAPIClient(connection: connection)
                                if let msg = try? await api.openWindowsCameraApp() {
                                    onToast(msg)
                                }
                            }
                        } label: {
                            Label("电脑端打开", systemImage: "macwindow")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .padding(18)
            }
            .navigationTitle("电脑实时摄像头")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { cam.start(connection: connection) }
            .onDisappear { cam.stop() }
            .sheet(item: $shareItem) { item in
                ActivityShareSheet(items: [item.image])
            }
        }
    }
}

private struct IdentifiableImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
