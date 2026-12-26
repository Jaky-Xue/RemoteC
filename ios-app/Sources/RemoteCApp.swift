import SwiftUI

@main
struct RemoteCApp: App {
    @StateObject private var appState = AppViewModel()

    var body: some Scene {
        WindowGroup {
            Group {
                if let session = appState.activeSession {
                    StreamView(
                        session: session,
                        onRequestFailover: {
                            Task { await appState.failoverReconnect() }
                        },
                        onDisconnect: {
                            appState.disconnect()
                        }
                    )
                    .id(session.id)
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
    @Published var connectStage: String = ""
    @Published var errorMessage: String?

    let hostStore = SavedHostStore()

    func connectSmart(
        lanIP: String,
        tailscaleIP: String,
        deviceNameHint: String = "",
        port: Int,
        pin: String,
        useHTTPS: Bool,
        codec: VideoCodecChoice,
        maxWidth: Int,
        fps: Int,
        quality: Int,
        autoSceneProfile: Bool = true
    ) async {
        isConnecting = true
        errorMessage = nil
        connectStage = "正在并行探测局域网与 Tailscale 最优路线..."
        defer {
            isConnecting = false
            connectStage = ""
        }

        let cleanLan = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTs = tailscaleIP.trimmingCharacters(in: .whitespacesAndNewlines)

        // Step 1: Parallel dual-path race probe (LAN vs Tailscale)
        let probe = await hostStore.probeDualPath(
            lanIP: cleanLan,
            tailscaleIP: cleanTs,
            port: port,
            useHTTPS: useHTTPS
        )

        let chosenIP: String
        let routeLabel: String
        let routeRtt: Int

        if let best = probe.bestRoute(lanIP: cleanLan, tailscaleIP: cleanTs) {
            chosenIP = best.0
            routeLabel = best.1
            routeRtt = best.2
        } else if !cleanLan.isEmpty {
            chosenIP = cleanLan
            routeLabel = cleanLan.hasPrefix("100.") ? "Tailscale" : "局域网"
            routeRtt = 35
        } else if !cleanTs.isEmpty {
            chosenIP = cleanTs
            routeLabel = "Tailscale"
            routeRtt = 35
        } else {
            errorMessage = "请输入电脑局域网 IP 或 Tailscale IP"
            return
        }

        // Step 2: Scene Auto-Profile selection (prevents blurry 2.8K starvation on campus Wi-Fi / 5G!)
        var effMaxWidth = maxWidth
        var effFPS = fps
        if autoSceneProfile {
            let isExternalOrHighRtt = (routeLabel == "Tailscale") || (routeRtt >= 25)
            if isExternalOrHighRtt {
                effMaxWidth = (maxWidth == 0 || maxWidth > 1920) ? 1920 : maxWidth
                effFPS = min(fps, 90)
            } else {
                effMaxWidth = (maxWidth == 0) ? 2240 : maxWidth
                effFPS = fps
            }
        }

        connectStage = "已优选 \(routeLabel) (\(routeRtt)ms)，正在安全鉴权..."

        do {
            let client = AuthClient()
            let auth = try await client.login(host: chosenIP, port: port, pin: pin, useHTTPS: useHTTPS)
            connectStage = "鉴权成功，正在唤醒显卡 120Hz 推流通道..."

            let native = try await client.createNativeSession(
                host: chosenIP,
                port: port,
                token: auth.token,
                useHTTPS: useHTTPS,
                codec: codec.rawValue,
                maxWidth: effMaxWidth,
                fps: effFPS,
                quality: quality
            )

            let finalTsIP = (probe.detectedTailscaleIP?.isEmpty == false)
                ? probe.detectedTailscaleIP!
                : (chosenIP.hasPrefix("100.") ? chosenIP : cleanTs)
            let finalLanIP = chosenIP.hasPrefix("100.") ? cleanLan : chosenIP
            let finalName = native.deviceName.isEmpty ? deviceNameHint : native.deviceName

            // Persist paired host for Moonlight-style 1-tap reconnect!
            hostStore.upsert(
                name: finalName,
                lanIP: finalLanIP,
                tailscaleIP: finalTsIP,
                port: port,
                pin: pin,
                useHTTPS: useHTTPS
            )

            activeSession = ActiveConnection(
                host: chosenIP,
                lanIP: finalLanIP,
                tailscaleIP: finalTsIP,
                routeLabel: routeLabel,
                httpPort: port,
                useHTTPS: useHTTPS,
                token: auth.token,
                pin: pin,
                sessionId: native.sessionId,
                udpPort: native.udpPort,
                tcpPort: native.tcpPort,
                deviceName: finalName,
                codec: codec,
                maxWidth: effMaxWidth,
                fps: effFPS,
                quality: quality
            )
        } catch {
            errorMessage = "[\(routeLabel) \(chosenIP)] \(error.localizedDescription)"
        }
    }

    /// Seamless mid-session route failover (e.g. Wi-Fi -> 5G Tailscale switch without returning to login!)
    func failoverReconnect() async {
        guard let cur = activeSession, !isConnecting else { return }
        await connectSmart(
            lanIP: cur.lanIP,
            tailscaleIP: cur.tailscaleIP,
            deviceNameHint: cur.deviceName,
            port: cur.httpPort,
            pin: cur.pin,
            useHTTPS: cur.useHTTPS,
            codec: cur.codec,
            maxWidth: cur.maxWidth,
            fps: cur.fps,
            quality: cur.quality,
            autoSceneProfile: false
        )
    }

    func disconnect() {
        activeSession = nil
    }
}

struct ActiveConnection: Identifiable {
    let id = UUID()
    let host: String
    let lanIP: String
    let tailscaleIP: String
    let routeLabel: String
    let httpPort: Int
    let useHTTPS: Bool
    let token: String
    let pin: String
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
    var label: String { self == .hevc ? "HEVC (推荐 · 更清晰省流)" : "H.264 (极速兼容)" }
}
