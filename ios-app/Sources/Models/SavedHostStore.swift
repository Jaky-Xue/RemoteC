import Foundation

struct SavedHost: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var lanIP: String
    var tailscaleIP: String
    var port: Int
    var pin: String
    var useHTTPS: Bool
    var lastConnectedAt: TimeInterval

    var displaySubtitle: String {
        var parts: [String] = []
        if !lanIP.isEmpty { parts.append("LAN \(lanIP)") }
        if !tailscaleIP.isEmpty { parts.append("TS \(tailscaleIP)") }
        return parts.joined(separator: " · ")
    }
}

struct RouteProbeResult {
    var lanRttMs: Int?
    var tailscaleRttMs: Int?
    var detectedTailscaleIP: String?
    var detectedDeviceName: String?

    /// Returns (chosenHostIP, routeLabel, rttMs)
    func bestRoute(lanIP: String, tailscaleIP: String) -> (String, String, Int)? {
        let lanClean = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let tsClean = (detectedTailscaleIP?.isEmpty == false ? detectedTailscaleIP! : tailscaleIP)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let l = lanRttMs, let t = tailscaleRttMs {
            // Prefer LAN if within +10ms of Tailscale, otherwise pick strictly lower RTT!
            if l <= t + 10 {
                return (lanClean, "局域网", l)
            } else {
                return (tsClean, "Tailscale", t)
            }
        }
        if let l = lanRttMs, !lanClean.isEmpty {
            return (lanClean, "局域网", l)
        }
        if let t = tailscaleRttMs, !tsClean.isEmpty {
            return (tsClean, "Tailscale", t)
        }
        return nil
    }
}

private struct HealthProbeResp: Decodable {
    let ok: Bool?
    let device_name: String?
    let tailscale_ip: String?
}

@MainActor
final class SavedHostStore: ObservableObject {
    @Published var hosts: [SavedHost] = []
    @Published var probeResults: [String: RouteProbeResult] = [:]

    private let storageKey = "remotec_saved_hosts_v3"
    private let probeSession: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.2
        cfg.timeoutIntervalForResource = 4.5
        self.probeSession = URLSession(configuration: cfg, delegate: RemoteCSessionDelegate(), delegateQueue: nil)
        load()
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) else {
            return
        }
        hosts = decoded.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
    }

    func persist() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func upsert(
        name: String,
        lanIP: String,
        tailscaleIP: String,
        port: Int,
        pin: String,
        useHTTPS: Bool
    ) {
        let cleanLan = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTs = tailscaleIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.isEmpty ? (cleanLan.isEmpty ? cleanTs : cleanLan) : name
        let now = Date().timeIntervalSince1970

        if let idx = hosts.firstIndex(where: {
            (!cleanTs.isEmpty && $0.tailscaleIP == cleanTs) ||
            (!cleanLan.isEmpty && $0.lanIP == cleanLan) ||
            ($0.name.lowercased() == cleanName.lowercased() && !cleanName.isEmpty)
        }) {
            hosts[idx].name = cleanName
            if !cleanLan.isEmpty { hosts[idx].lanIP = cleanLan }
            if !cleanTs.isEmpty { hosts[idx].tailscaleIP = cleanTs }
            hosts[idx].port = port
            if !pin.isEmpty { hosts[idx].pin = pin }
            hosts[idx].useHTTPS = useHTTPS
            hosts[idx].lastConnectedAt = now
        } else {
            let id = !cleanTs.isEmpty ? cleanTs : (!cleanLan.isEmpty ? cleanLan : UUID().uuidString)
            hosts.insert(
                SavedHost(
                    id: id,
                    name: cleanName,
                    lanIP: cleanLan,
                    tailscaleIP: cleanTs,
                    port: port,
                    pin: pin,
                    useHTTPS: useHTTPS,
                    lastConnectedAt: now
                ),
                at: 0
            )
        }
        hosts.sort { $0.lastConnectedAt > $1.lastConnectedAt }
        persist()
    }

    func remove(id: String) {
        hosts.removeAll { $0.id == id }
        probeResults.removeValue(forKey: id)
        persist()
    }

    func probeAll() {
        for host in hosts {
            Task {
                let res = await probeDualPath(
                    lanIP: host.lanIP,
                    tailscaleIP: host.tailscaleIP,
                    port: host.port,
                    useHTTPS: host.useHTTPS
                )
                probeResults[host.id] = res
                if let ts = res.detectedTailscaleIP, !ts.isEmpty, host.tailscaleIP != ts {
                    upsert(
                        name: res.detectedDeviceName ?? host.name,
                        lanIP: host.lanIP,
                        tailscaleIP: ts,
                        port: host.port,
                        pin: host.pin,
                        useHTTPS: host.useHTTPS
                    )
                }
            }
        }
    }

    /// Concurrently races LAN IP and Tailscale IP (/api/health) and measures real RTT for both!
    func probeDualPath(lanIP: String, tailscaleIP: String, port: Int, useHTTPS: Bool) async -> RouteProbeResult {
        let cleanLan = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTs = tailscaleIP.trimmingCharacters(in: .whitespacesAndNewlines)

        async let lanProbe: (Int, HealthProbeResp?)? = (!cleanLan.isEmpty && cleanLan != cleanTs)
            ? probeSingle(ip: cleanLan, port: port, useHTTPS: useHTTPS)
            : nil
        async let tsProbe: (Int, HealthProbeResp?)? = !cleanTs.isEmpty
            ? probeSingle(ip: cleanTs, port: port, useHTTPS: useHTTPS)
            : nil

        let (lanRes, tsRes) = await (lanProbe, tsProbe)
        var result = RouteProbeResult()
        if let lanRes {
            result.lanRttMs = lanRes.0
            if let ts = lanRes.1?.tailscale_ip, !ts.isEmpty { result.detectedTailscaleIP = ts }
            if let dev = lanRes.1?.device_name, !dev.isEmpty { result.detectedDeviceName = dev }
        }
        if let tsRes {
            result.tailscaleRttMs = tsRes.0
            if let ts = tsRes.1?.tailscale_ip, !ts.isEmpty { result.detectedTailscaleIP = ts }
            if let dev = tsRes.1?.device_name, !dev.isEmpty { result.detectedDeviceName = dev }
        }
        return result
    }

    private func probeSingle(ip: String, port: Int, useHTTPS: Bool) async -> (Int, HealthProbeResp?)? {
        let scheme = useHTTPS ? "https" : "http"
        guard let url = URL(string: "\(scheme)://\(ip):\(port)/api/health") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = ip.hasPrefix("100.") ? 4.0 : 2.5
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let (data, resp) = try await probeSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            let ms = max(1, Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))
            let decoded = try? JSONDecoder().decode(HealthProbeResp.self, from: data)
            return (ms, decoded)
        } catch {
            return nil
        }
    }
}
