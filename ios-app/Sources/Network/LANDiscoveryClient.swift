import Darwin
import Foundation

struct DiscoveredHost: Identifiable, Equatable {
    let ip: String
    let tailscaleIP: String
    let deviceName: String
    let httpPort: Int
    let useHTTPS: Bool
    var lastSeen: CFAbsoluteTime

    var id: String { "\(ip):\(httpPort)" }
}

private struct BeaconPayload: Decodable {
    let app: String?
    let device: String?
    let ip: String?
    let tailscale_ip: String?
    let port: Int?
    let https: Bool?
}

/// Passive UDP broadcast listener on port 8768 for Moonlight-style automatic LAN PC discovery.
final class LANDiscoveryClient: ObservableObject {
    @Published var hosts: [DiscoveredHost] = []

    private var fd: Int32 = -1
    private var running = false
    private let queue = DispatchQueue(label: "remotec.lan.discovery", qos: .utility)

    func start() {
        guard !running else { return }
        running = true
        queue.async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        running = false
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func runLoop() {
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return }
        self.fd = sock

        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(8768).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(sock)
            self.fd = -1
            return
        }

        var buf = [UInt8](repeating: 0, count: 2048)
        while running {
            let n = Darwin.recv(sock, &buf, buf.count, 0)
            let now = CFAbsoluteTimeGetCurrent()
            if n > 0 {
                let data = Data(buf[0..<n])
                if let p = try? JSONDecoder().decode(BeaconPayload.self, from: data),
                   p.app == "RemoteC",
                   let ip = p.ip, !ip.isEmpty {
                    let host = DiscoveredHost(
                        ip: ip,
                        tailscaleIP: p.tailscale_ip ?? "",
                        deviceName: p.device ?? "Windows PC",
                        httpPort: p.port ?? 8765,
                        useHTTPS: p.https ?? true,
                        lastSeen: now
                    )
                    DispatchQueue.main.async {
                        if let idx = self.hosts.firstIndex(where: { $0.id == host.id }) {
                            self.hosts[idx] = host
                        } else {
                            self.hosts.append(host)
                        }
                    }
                }
            }
            // Prune offline PCs after 8 seconds
            DispatchQueue.main.async {
                self.hosts.removeAll { now - $0.lastSeen > 8.0 }
            }
        }

        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}
