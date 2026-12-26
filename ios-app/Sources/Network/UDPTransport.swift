import Foundation
import Network
import UIKit

enum TransportPreference: Int, CaseIterable, Identifiable {
    case autoUDPFEC = 0
    case forceUDPFEC = 1
    case forceTCP = 2

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .autoUDPFEC: return "UDP+FEC 电竞 (自动)"
        case .forceUDPFEC: return "强制 UDP+FEC"
        case .forceTCP: return "稳定 TCP"
        }
    }
}

enum NetworkHealthLevel: String {
    case excellent = "极佳"
    case good = "良好"
    case congested = "波动"
}

private struct InFlightFECFrame {
    let frameId: UInt32
    let isKeyframe: Bool
    let isHEVC: Bool
    let dataCount: Int
    let parityCount: Int
    let width: UInt16
    let height: UInt16
    let originalLen: Int
    let shardSize: Int
    let ptsUs: UInt64
    let createdAt: CFAbsoluteTime
    var shards: [Int: Data]
}

/// Moonlight/Sunshine-grade Dual-Channel 120FPS Transport Engine:
///   - Channel 1 (TCP 8767, TCP_NODELAY): Reliable control, instant input, VIDEO_CONFIG, ABR telemetry & fallback
///   - Channel 2 (UDP 8766 + GF(256) Cauchy Reed-Solomon FEC): Zero HoL-blocking gaming video stream!
final class UDPTransport: ObservableObject {
    @Published var isConnected = false
    @Published var hasFirstFrame = false
    @Published var connectionStage: String = "正在建立极速通道..."
    @Published var fps: Int = 0
    @Published var serverFps: Int = 0
    @Published var rttMs: Int = 0
    @Published var bitrateMbps: Double = 0
    @Published var videoWidth: Int = 0
    @Published var videoHeight: Int = 0
    @Published var activeCodecLabel: String = "HEVC"
    @Published var activeTransportLabel: String = "连接中"
    @Published var fecRecoveredTotal: Int = 0
    @Published var droppedFramesTotal: Int = 0
    @Published var networkHealth: NetworkHealthLevel = .excellent

    let renderer = HardwareVideoRenderer()
    var onNeedsFailover: (() -> Void)?

    private let host: String
    private let tcpPort: UInt16
    private let udpPort: UInt16
    private let sessionId: UInt32
    private var codec: VideoCodecChoice
    private var maxWidth: Int
    private var targetFPS: Int
    private var quality: Int
    private var transportPref: TransportPreference = .autoUDPFEC
    private var fecPercent: Int = 22
    private var bitrateLimitMbps: Int = 0

    private var tcpConn: NWConnection?
    private var udpConn: NWConnection?
    private var pathMonitor: NWPathMonitor?
    private var lastPathInterfaceType: NWInterface.InterfaceType?
    private var consecutiveFailures = 0
    private var udpBound = false

    private let rxQueue = DispatchQueue(label: "remotec.native.rx", qos: .userInteractive)
    private let txQueue = DispatchQueue(label: "remotec.native.tx", qos: .userInteractive)
    private var heartbeatTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var fgObserver: NSObjectProtocol?

    // Streaming TCP receive buffer
    private var rxBuffer = Data()
    private var rxReadOffset = 0

    // Sliding window FEC frame reassembler (Moonlight-style zero-stall window)
    private var fecFrames: [UInt32: InFlightFECFrame] = [:]
    private var lastSubmittedFrameId: UInt32 = 0
    private var hasSubmittedFrame = false

    private var lastIdrRequestTime: CFAbsoluteTime = 0
    private var framesInWindow = 0
    private var bytesInWindow: Int64 = 0
    private var fecRecoveredInWindow = 0
    private var droppedInWindow = 0
    private var latestRttMs = 1
    private var stopped = false

    init(session: ActiveConnection) {
        self.host = session.host
        self.tcpPort = session.tcpPort
        self.udpPort = session.udpPort
        self.sessionId = session.sessionId
        self.codec = session.codec
        self.maxWidth = session.maxWidth
        self.targetFPS = session.fps
        self.quality = session.quality
        self.activeCodecLabel = session.codec == .hevc ? "HEVC" : "H.264"

        self.renderer.onNeedKeyframe = { [weak self] in
            self?.requestKeyframeThrottled()
        }
    }

    func start() {
        stop()
        stopped = false

        fgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.renderer.flushAndReset()
            self?.sendUDPBind()
            self?.requestKeyframeThrottled(force: true)
        }

        openTCPConnection()
        openUDPConnection()
        startTimers()
        startNetworkMonitor()
    }

    private func startNetworkMonitor() {
        pathMonitor?.cancel()
        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { [weak self] path in
            guard let self, !self.stopped else { return }
            let curType: NWInterface.InterfaceType? =
                path.usesInterfaceType(.wifi) ? .wifi :
                (path.usesInterfaceType(.cellular) ? .cellular :
                 (path.usesInterfaceType(.wiredEthernet) ? .wiredEthernet : nil))
            if let prev = self.lastPathInterfaceType, prev != curType, path.status == .satisfied {
                // Network switched (e.g., Wi-Fi <-> 5G)! Trigger dual-path Tailscale failover!
                DispatchQueue.main.async {
                    self.connectionStage = "检测到网络切换，正在自动切换最优路线..."
                    self.onNeedsFailover?()
                }
            }
            self.lastPathInterfaceType = curType
        }
        mon.start(queue: rxQueue)
        pathMonitor = mon
    }

    private func openTCPConnection() {
        guard !stopped else { return }
        rxBuffer.removeAll(keepingCapacity: true)
        rxReadOffset = 0

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.enableKeepalive = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.serviceClass = .interactiveVideo

        guard let nwPort = NWEndpoint.Port(rawValue: tcpPort) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.tcpConn = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.consecutiveFailures = 0
                DispatchQueue.main.async {
                    self.isConnected = true
                    self.connectionStage = "通道已就绪，正在等待显卡首帧出图..."
                }
                self.sendHello()
                self.sendStreamOptions()
                self.sendUDPBind()
                self.readNextTCPChunk()
            case .failed, .cancelled:
                DispatchQueue.main.async { self.isConnected = false }
                if !self.stopped {
                    self.consecutiveFailures += 1
                    if self.consecutiveFailures >= 2 {
                        DispatchQueue.main.async {
                            self.connectionStage = "当前路线中断，正在切换 LAN / Tailscale 备用路线..."
                            self.onNeedsFailover?()
                        }
                    } else {
                        self.rxQueue.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                            self?.openTCPConnection()
                        }
                    }
                }
            default:
                break
            }
        }

        conn.start(queue: rxQueue)
    }

    private func openUDPConnection() {
        guard !stopped else { return }
        udpBound = false
        fecFrames.removeAll(keepingCapacity: true)
        hasSubmittedFrame = false

        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo
        guard let nwPort = NWEndpoint.Port(rawValue: udpPort) else { return }
        let uconn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.udpConn = uconn

        uconn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                self.sendUDPBind()
                self.readNextUDPDatagram()
            }
        }
        uconn.start(queue: rxQueue)
    }

    func stop() {
        stopped = true
        if let obs = fgObserver {
            NotificationCenter.default.removeObserver(obs)
            fgObserver = nil
        }
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        statsTimer?.cancel()
        statsTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        tcpConn?.cancel()
        tcpConn = nil
        udpConn?.cancel()
        udpConn = nil
        udpBound = false
        fecFrames.removeAll()
        renderer.flushAndReset()
        DispatchQueue.main.async {
            self.isConnected = false
            self.hasFirstFrame = false
            self.fps = 0
            self.bitrateMbps = 0
        }
    }

    func updateStreamConfig(codec: VideoCodecChoice, maxWidth: Int, fps: Int, quality: Int) {
        self.codec = codec
        self.maxWidth = maxWidth
        self.targetFPS = fps
        self.quality = quality
        DispatchQueue.main.async {
            self.activeCodecLabel = codec == .hevc ? "HEVC" : "H.264"
        }
        sendHello()
        requestKeyframeThrottled(force: true)
    }

    func updateAdvancedOptions(transport: TransportPreference, fecPercent: Int, bitrateMbps: Int) {
        self.transportPref = transport
        self.fecPercent = max(10, min(40, fecPercent))
        self.bitrateLimitMbps = max(0, min(60, bitrateMbps))
        sendStreamOptions()
        if transport != .forceTCP {
            sendUDPBind()
        }
        requestKeyframeThrottled(force: true)
    }

    func switchMonitor(_ monitorIndex: UInt8) {
        sendTCPFramed(RCProtocol.buildSwitchMonitor(sessionId: sessionId, monitor: monitorIndex))
    }

    private func startTimers() {
        let hb = DispatchSource.makeTimerSource(queue: txQueue)
        hb.schedule(deadline: .now() + 1.0, repeating: 1.5)
        hb.setEventHandler { [weak self] in
            guard let self else { return }
            self.sendHello()
            if self.transportPref != .forceTCP {
                self.sendUDPBind()
            }
        }
        hb.resume()
        self.heartbeatTimer = hb

        let st = DispatchSource.makeTimerSource(queue: rxQueue)
        st.schedule(deadline: .now() + 1.0, repeating: 1.0)
        st.setEventHandler { [weak self] in
            guard let self else { return }
            let count = self.framesInWindow
            let bytes = self.bytesInWindow
            let fecRec = self.fecRecoveredInWindow
            let dropped = self.droppedInWindow
            self.framesInWindow = 0
            self.bytesInWindow = 0
            self.fecRecoveredInWindow = 0
            self.droppedInWindow = 0

            let mbps = Double(bytes * 8) / 1_000_000.0
            let rtt = self.latestRttMs
            let health: NetworkHealthLevel
            if dropped >= 2 || rtt > 55 {
                health = .congested
            } else if dropped > 0 || rtt > 22 || fecRec >= 6 {
                health = .good
            } else {
                health = .excellent
            }

            // Send Sunshine/Moonlight ABR telemetry feedback to Windows server!
            self.sendTCPFramed(
                RCProtocol.buildClientStats(
                    sessionId: self.sessionId,
                    recvFpsX10: UInt16(min(65535, count * 10)),
                    fecRecovered: UInt16(min(65535, fecRec)),
                    dropped: UInt16(min(65535, dropped)),
                    rttMs: UInt16(min(65535, rtt))
                )
            )

            DispatchQueue.main.async {
                self.fps = count
                self.bitrateMbps = mbps
                self.fecRecoveredTotal += fecRec
                self.droppedFramesTotal += dropped
                self.networkHealth = health
            }
        }
        st.resume()
        self.statsTimer = st
    }

    private func sendHello() {
        let nowUs = UInt64(CFAbsoluteTimeGetCurrent() * 1_000_000)
        let pkt = RCProtocol.buildHello(
            sessionId: sessionId,
            codecId: codec.protoId,
            maxWidth: UInt16(max(0, min(65535, maxWidth))),
            fps: UInt8(max(30, min(120, targetFPS))),
            quality: UInt8(max(50, min(95, quality))),
            clientTsUs: nowUs
        )
        sendTCPFramed(pkt)
    }

    private func sendStreamOptions() {
        let pkt = RCProtocol.buildStreamOptions(
            sessionId: sessionId,
            transportPref: UInt8(transportPref.rawValue),
            fecPercent: UInt8(fecPercent),
            bitrateMbps: UInt8(bitrateLimitMbps)
        )
        sendTCPFramed(pkt)
    }

    private func sendUDPBind() {
        let pkt = RCProtocol.buildUDPBind(sessionId: sessionId)
        txQueue.async { [weak self] in
            self?.udpConn?.send(content: pkt, completion: .idempotent)
        }
    }

    func requestKeyframeThrottled(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastIdrRequestTime) < 0.22 {
            return
        }
        lastIdrRequestTime = now
        sendTCPFramed(RCProtocol.buildRequestIDR(sessionId: sessionId))
    }

    private func sendTCPFramed(_ payload: Data) {
        var framed = Data(capacity: 4 + payload.count)
        framed.appendLE(UInt32(payload.count))
        framed.append(payload)
        txQueue.async { [weak self] in
            self?.tcpConn?.send(content: framed, completion: .idempotent)
        }
    }

    // MARK: - Sub-Millisecond Binary Input Senders (Over Reliable TCP_NODELAY)

    func sendMouseAbs(nx: Float, ny: Float, monitor: UInt8 = 1) {
        sendTCPFramed(RCProtocol.buildMouseAbs(sessionId: sessionId, monitor: monitor, nx: nx, ny: ny))
    }

    func sendMouseRel(dx: Float, dy: Float) {
        sendTCPFramed(RCProtocol.buildMouseRel(sessionId: sessionId, dx: dx, dy: dy))
    }

    func sendMouseButton(_ button: MouseButton, action: MouseAction, nx: Float = -1, ny: Float = -1, monitor: UInt8 = 1) {
        sendTCPFramed(RCProtocol.buildMouseButton(sessionId: sessionId, monitor: monitor, button: button, action: action, nx: nx, ny: ny))
    }

    func sendMouseWheel(dx: Float, dy: Float) {
        sendTCPFramed(RCProtocol.buildMouseWheel(sessionId: sessionId, dx: dx, dy: dy))
    }

    func sendKey(vk: UInt16, action: KeyAction = .tap) {
        sendTCPFramed(RCProtocol.buildKey(sessionId: sessionId, action: action, vk: vk))
    }

    func sendHotkey(_ vks: [UInt16]) {
        sendTCPFramed(RCProtocol.buildHotkey(sessionId: sessionId, vks: vks))
    }

    func sendUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        sendTCPFramed(RCProtocol.buildUnicodeText(sessionId: sessionId, text: text))
    }

    // MARK: - Channel 2: UDP 8766 Gaming Reed-Solomon FEC Receiver

    private func readNextUDPDatagram() {
        udpConn?.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.bytesInWindow += Int64(data.count)
                self.handleUDPDatagram(data)
            }
            if error == nil && !self.stopped {
                self.readNextUDPDatagram()
            }
        }
    }

    private func handleUDPDatagram(_ data: Data) {
        guard let first = data.first else { return }
        if first == RCPacketType.udpBound.rawValue {
            if !udpBound {
                udpBound = true
                DispatchQueue.main.async { self.activeTransportLabel = "UDP+FEC" }
            }
            return
        }

        guard first == RCPacketType.fecShard.rawValue,
              let shard = RCProtocol.parseFECShard(data) else { return }

        if !udpBound {
            udpBound = true
            DispatchQueue.main.async { self.activeTransportLabel = "UDP+FEC" }
        }

        let fid = shard.frameId
        if hasSubmittedFrame && isFrameOlderOrEqual(fid, lastSubmittedFrameId) {
            return
        }

        if var existing = fecFrames[fid] {
            existing.shards[shard.shardIndex] = shard.payload
            fecFrames[fid] = existing
        } else {
            fecFrames[fid] = InFlightFECFrame(
                frameId: fid,
                isKeyframe: shard.isKeyframe,
                isHEVC: shard.isHEVC,
                dataCount: shard.dataShards,
                parityCount: shard.parityShards,
                width: shard.width,
                height: shard.height,
                originalLen: shard.originalLen,
                shardSize: shard.shardSize,
                ptsUs: shard.ptsUs,
                createdAt: CFAbsoluteTimeGetCurrent(),
                shards: [shard.shardIndex: shard.payload]
            )
        }

        if let ready = fecFrames[fid], ready.shards.count >= ready.dataCount {
            if let (frameBytes, recovered) = ReedSolomonFEC.shared.decode(
                shards: ready.shards,
                dataCount: ready.dataCount,
                parityCount: ready.parityCount,
                originalLen: ready.originalLen,
                shardSize: ready.shardSize
            ) {
                // Check if any older frames were skipped/unrecoverable -> request fast IDR if not a keyframe
                var skipped = 0
                for oldId in fecFrames.keys where isFrameOlder(oldId, fid) {
                    fecFrames.removeValue(forKey: oldId)
                    skipped += 1
                }
                fecFrames.removeValue(forKey: fid)

                if skipped > 0 && !ready.isKeyframe {
                    droppedInWindow += skipped
                    requestKeyframeThrottled()
                }
                if recovered {
                    fecRecoveredInWindow += 1
                }

                lastSubmittedFrameId = fid
                hasSubmittedFrame = true
                deliverDecodedFrame(
                    payload: frameBytes,
                    isKey: ready.isKeyframe,
                    isHEVC: ready.isHEVC,
                    width: Int(ready.width),
                    height: Int(ready.height),
                    ptsUs: ready.ptsUs
                )
                return
            }
        }

        // Prune ancient incomplete frames (> 45ms old) to keep latency ultra-low
        if fecFrames.count > 6 {
            let now = CFAbsoluteTimeGetCurrent()
            var pruned = 0
            for (k, v) in fecFrames where (now - v.createdAt) > 0.045 {
                fecFrames.removeValue(forKey: k)
                pruned += 1
            }
            if pruned > 0 {
                droppedInWindow += pruned
                requestKeyframeThrottled()
            }
        }
    }

    @inline(__always)
    private func isFrameOlder(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) < 0
    }

    @inline(__always)
    private func isFrameOlderOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) <= 0
    }

    // MARK: - Channel 1: TCP 8767 Control + Reliable Fallback Reader

    private func readNextTCPChunk() {
        tcpConn?.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.bytesInWindow += Int64(data.count)
                self.rxBuffer.append(data)
                self.drainCompleteTCPFrames()
            }
            if isComplete || error != nil {
                self.tcpConn?.cancel()
                return
            }
            if !self.stopped {
                self.readNextTCPChunk()
            }
        }
    }

    private func drainCompleteTCPFrames() {
        while rxBuffer.count - rxReadOffset >= 4 {
            let msgLen = Int(rxBuffer.readLE(UInt32.self, at: rxReadOffset))
            if msgLen <= 0 || msgLen > 6_000_000 {
                tcpConn?.cancel()
                return
            }
            let totalNeeded = 4 + msgLen
            guard rxBuffer.count - rxReadOffset >= totalNeeded else { break }
            let bodyStart = rxReadOffset + 4
            let bodyEnd = bodyStart + msgLen
            let msg = rxBuffer.subdata(in: bodyStart..<bodyEnd)
            rxReadOffset = bodyEnd
            handleTCPMessage(msg)
        }

        if rxReadOffset > 0 {
            if rxReadOffset == rxBuffer.count {
                rxBuffer.removeAll(keepingCapacity: true)
                rxReadOffset = 0
            } else if rxReadOffset >= 131_072 {
                rxBuffer.removeSubrange(0..<rxReadOffset)
                rxReadOffset = 0
            }
        }
    }

    private func handleTCPMessage(_ data: Data) {
        guard let first = data.first else { return }

        if first == RCPacketType.pong.rawValue, data.count >= 11 {
            let echoedUs = data.readLE(UInt64.self, at: 1)
            let srvFpsX10 = Int(data.readLE(UInt16.self, at: 9))
            let usingUdp = data.count >= 12 ? (data[11] == 1) : udpBound
            let nowUs = UInt64(CFAbsoluteTimeGetCurrent() * 1_000_000)
            let rtt = nowUs >= echoedUs ? max(1, Int((nowUs - echoedUs) / 1000)) : 1
            self.latestRttMs = rtt
            DispatchQueue.main.async {
                self.rttMs = rtt
                self.serverFps = srvFpsX10 / 10
                self.activeTransportLabel = usingUdp ? "UDP+FEC" : "TCP"
            }
            return
        }

        if first == RCPacketType.videoConfig.rawValue {
            if let cfg = RCProtocol.parseVideoConfig(data) {
                renderer.updateConfig(cfg)
                DispatchQueue.main.async {
                    self.videoWidth = Int(cfg.width)
                    self.videoHeight = Int(cfg.height)
                    self.activeCodecLabel = cfg.isHEVC ? "HEVC" : "H.264"
                }
            }
            return
        }

        if first == RCPacketType.videoFrame.rawValue, data.count > 14 {
            let flags = data[1]
            let isKey = (flags & 1) != 0
            let isHEVC = (flags & 2) != 0
            let w = Int(data.readLE(UInt16.self, at: 2))
            let h = Int(data.readLE(UInt16.self, at: 4))
            let ptsUs = data.readLE(UInt64.self, at: 6)
            let payload = data.subdata(in: 14..<data.count)
            DispatchQueue.main.async {
                if self.activeTransportLabel != "TCP" { self.activeTransportLabel = "TCP" }
            }
            deliverDecodedFrame(payload: payload, isKey: isKey, isHEVC: isHEVC, width: w, height: h, ptsUs: ptsUs)
        }
    }

    private func deliverDecodedFrame(payload: Data, isKey: Bool, isHEVC: Bool, width: Int, height: Int, ptsUs: UInt64) {
        framesInWindow += 1
        renderer.enqueueFrame(data: payload, isKeyframe: isKey, ptsUs: ptsUs)
        if !hasFirstFrame || videoWidth != width || videoHeight != height {
            DispatchQueue.main.async {
                if !self.hasFirstFrame { self.hasFirstFrame = true }
                self.videoWidth = width
                self.videoHeight = height
                self.activeCodecLabel = isHEVC ? "HEVC" : "H.264"
            }
        }
    }
}
