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

enum RouteModeChoice: Int, CaseIterable, Identifiable {
    case auto = 0
    case lanOnly = 1
    case tailscaleOnly = 2

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .auto: return "智能双路"
        case .lanOnly: return "仅局域网"
        case .tailscaleOnly: return "仅 Tailscale"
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
        autoSceneProfile: Bool = true,
        routeMode: RouteModeChoice = .auto
    ) async {
        isConnecting = true
        errorMessage = nil
        defer {
            isConnecting = false
            connectStage = ""
        }

        let cleanLan = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTs = tailscaleIP.trimmingCharacters(in: .whitespacesAndNewlines)

        // Build ordered candidate routes based on RouteModeChoice + live parallel probe!
        var candidates: [(ip: String, label: String, rtt: Int)] = []
        var detectedTs: String? = nil

        if routeMode == .lanOnly {
            guard !cleanLan.isEmpty else {
                errorMessage = "请先填写电脑局域网 IP"
                return
            }
            candidates = [(cleanLan, "局域网", 15)]
        } else if routeMode == .tailscaleOnly {
            guard !cleanTs.isEmpty else {
                errorMessage = "请先填写电脑 Tailscale IP（如 100.115.207.36）"
                return
            }
            candidates = [(cleanTs, "Tailscale", 35)]
        } else {
            connectStage = "正在并行探测局域网与 Tailscale 最优路线..."
            let probe = await hostStore.probeDualPath(
                lanIP: cleanLan,
                tailscaleIP: cleanTs,
                port: port,
                useHTTPS: useHTTPS
            )
            detectedTs = probe.detectedTailscaleIP
            let effTs = (detectedTs?.isEmpty == false) ? detectedTs! : cleanTs

            if let best = probe.bestRoute(lanIP: cleanLan, tailscaleIP: effTs) {
                candidates.append((best.0, best.1, best.2))
                // Add the other route as automatic backup!
                if best.1 == "局域网", !effTs.isEmpty, effTs != best.0 {
                    candidates.append((effTs, "Tailscale", probe.tailscaleRttMs ?? 40))
                } else if best.1 == "Tailscale", !cleanLan.isEmpty, cleanLan != best.0 {
                    candidates.append((cleanLan, "局域网", probe.lanRttMs ?? 30))
                }
            } else {
                // Both fast probes timed out: try Tailscale AND LAN sequentially so cold Tailscale tunnels still connect!
                if !effTs.isEmpty { candidates.append((effTs, "Tailscale", 45)) }
                if !cleanLan.isEmpty && cleanLan != effTs { candidates.append((cleanLan, "局域网", 30)) }
            }
        }

        guard !candidates.isEmpty else {
            errorMessage = "请输入电脑局域网 IP 或 Tailscale IP"
            return
        }

        var errors: [String] = []
        let client = AuthClient()

        for cand in candidates {
            var effMaxWidth = maxWidth
            var effFPS = fps
            if autoSceneProfile {
                let isExternalOrHighRtt = (cand.label == "Tailscale") || (cand.rtt >= 25)
                if isExternalOrHighRtt {
                    effMaxWidth = (maxWidth == 0 || maxWidth > 1920) ? 1920 : maxWidth
                    effFPS = min(fps, 90)
                } else {
                    effMaxWidth = (maxWidth == 0) ? 2240 : maxWidth
                    effFPS = fps
                }
            }

            connectStage = "正在通过 \(cand.label) (\(cand.ip)) 鉴权连接..."
            do {
                let auth = try await client.login(host: cand.ip, port: port, pin: pin, useHTTPS: useHTTPS)
                connectStage = "鉴权成功，正在唤醒显卡 120Hz 推流通道..."

                let native = try await client.createNativeSession(
                    host: cand.ip,
                    port: port,
                    token: auth.token,
                    useHTTPS: useHTTPS,
                    codec: codec.rawValue,
                    maxWidth: effMaxWidth,
                    fps: effFPS,
                    quality: quality
                )

                let finalTsIP = (detectedTs?.isEmpty == false)
                    ? detectedTs!
                    : (cand.ip.hasPrefix("100.") ? cand.ip : cleanTs)
                let finalLanIP = cand.ip.hasPrefix("100.") ? cleanLan : cand.ip
                let finalName = native.deviceName.isEmpty ? deviceNameHint : native.deviceName

                hostStore.upsert(
                    name: finalName,
                    lanIP: finalLanIP,
                    tailscaleIP: finalTsIP,
                    port: port,
                    pin: pin,
                    useHTTPS: useHTTPS
                )

                activeSession = ActiveConnection(
                    host: cand.ip,
                    lanIP: finalLanIP,
                    tailscaleIP: finalTsIP,
                    routeLabel: cand.label,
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
                return
            } catch {
                errors.append("\(cand.label)(\(cand.ip)): \(error.localizedDescription)")
            }
        }

        errorMessage = errors.joined(separator: "\n") + "\n提示：请确认电脑端 RemoteC 已运行；若用 Tailscale 请确认 iPad 与电脑已登录同一 Tailscale 账号并开启开关；若用局域网请确认两设备在同一 Wi-Fi 且已授予 iPad「本地网络」权限。"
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
