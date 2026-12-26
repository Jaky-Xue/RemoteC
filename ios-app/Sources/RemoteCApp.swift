import SwiftUI

@main
struct RemoteCApp: App {
    @StateObject private var appState = AppViewModel()

    var body: some Scene {
        WindowGroup {
            Group {
                if let session = appState.activeSession {
                    StreamView(session: session, onDisconnect: {
                        appState.disconnect()
                    })
                } else {
                    ConnectView(appState: appState)
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var activeSession: ActiveConnection?
    @Published var isConnecting = false
    @Published var errorMessage: String?

    func connect(
        host: String,
        port: Int,
        pin: String,
        useHTTPS: Bool,
        codec: VideoCodecChoice,
        maxWidth: Int,
        fps: Int,
        quality: Int
    ) async {
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }

        do {
            let client = AuthClient()
            let auth = try await client.login(host: host, port: port, pin: pin, useHTTPS: useHTTPS)
            let native = try await client.createNativeSession(
                host: host,
                port: port,
                token: auth.token,
                useHTTPS: useHTTPS,
                codec: codec.rawValue,
                maxWidth: maxWidth,
                fps: fps,
                quality: quality
            )
            activeSession = ActiveConnection(
                host: host,
                httpPort: port,
                useHTTPS: useHTTPS,
                token: auth.token,
                sessionId: native.sessionId,
                udpPort: native.udpPort,
                tcpPort: native.tcpPort,
                deviceName: native.deviceName,
                codec: codec,
                maxWidth: maxWidth,
                fps: fps,
                quality: quality
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func disconnect() {
        activeSession = nil
    }
}

struct ActiveConnection: Identifiable {
    let id = UUID()
    let host: String
    let httpPort: Int
    let useHTTPS: Bool
    let token: String
    let sessionId: UInt32
    let udpPort: UInt16
    let tcpPort: UInt16
    let deviceName: String
    var codec: VideoCodecChoice
    var maxWidth: Int
    var fps: Int
    var quality: Int
}

enum VideoCodecChoice: String, CaseIterable, Identifiable {
    case hevc = "hevc"
    case h264 = "h264"

    var id: String { rawValue }
    var protoId: UInt8 { self == .hevc ? 2 : 1 }
    var label: String { self == .hevc ? "HEVC (推荐 · 更清晰省流)" : "H.264 (极速 120FPS)" }
}
