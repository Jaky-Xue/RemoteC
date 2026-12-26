import Foundation
import Network
import UIKit

/// High-throughput zero-drop binary TCP_NODELAY 120FPS transport (port 8767).
/// Uses a pipelined 256KB streaming chunk reader with an in-memory parse buffer
/// (zero per-frame GCD hops!) feeding complete HEVC/H.264 frames directly into VideoToolbox.
final class UDPTransport: ObservableObject {
    @Published var isConnected = false
    @Published var fps: Int = 0
    @Published var serverFps: Int = 0
    @Published var rttMs: Int = 0
    @Published var bitrateMbps: Double = 0
    @Published var videoWidth: Int = 0
    @Published var videoHeight: Int = 0
    @Published var activeCodecLabel: String = "HEVC"

    let renderer = HardwareVideoRenderer()

    private let host: String
    private let tcpPort: UInt16
    private let sessionId: UInt32
    private var codec: VideoCodecChoice
    private var maxWidth: Int
    private var targetFPS: Int
    private var quality: Int

    private var connection: NWConnection?
    private let rxQueue = DispatchQueue(label: "remotec.native.rx", qos: .userInteractive)
    private let txQueue = DispatchQueue(label: "remotec.native.tx", qos: .userInteractive)
    private var heartbeatTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var fgObserver: NSObjectProtocol?

    // Streaming receive buffer (parsed in tight loop with O(1) read cursor)
    private var rxBuffer = Data()
    private var rxReadOffset = 0

    private var lastIdrRequestTime: CFAbsoluteTime = 0
    private var framesInWindow = 0
    private var bytesInWindow: Int64 = 0
    private var stopped = false

    init(session: ActiveConnection) {
        self.host = session.host
        self.tcpPort = session.tcpPort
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
            self?.requestKeyframeThrottled(force: true)
        }

        openConnection()
        startTimers()
    }

    private func openConnection() {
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
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async { self.isConnected = true }
                self.sendHello()
                self.readNextChunk()
            case .failed, .cancelled:
                DispatchQueue.main.async { self.isConnected = false }
                if !self.stopped {
                    self.rxQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.openConnection()
                    }
                }
            default:
                break
            }
        }

        conn.start(queue: rxQueue)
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
        connection?.cancel()
        connection = nil
        renderer.flushAndReset()
        DispatchQueue.main.async {
            self.isConnected = false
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

    func switchMonitor(_ monitorIndex: UInt8) {
        sendFramed(RCProtocol.buildSwitchMonitor(sessionId: sessionId, monitor: monitorIndex))
    }

    private func startTimers() {
        let hb = DispatchSource.makeTimerSource(queue: txQueue)
        hb.schedule(deadline: .now() + 1.0, repeating: 1.5)
        hb.setEventHandler { [weak self] in
            self?.sendHello()
        }
        hb.resume()
        self.heartbeatTimer = hb

        let st = DispatchSource.makeTimerSource(queue: rxQueue)
        st.schedule(deadline: .now() + 1.0, repeating: 1.0)
        st.setEventHandler { [weak self] in
            guard let self else { return }
            let count = self.framesInWindow
            let bytes = self.bytesInWindow
            self.framesInWindow = 0
            self.bytesInWindow = 0
            let mbps = Double(bytes * 8) / 1_000_000.0
            DispatchQueue.main.async {
                self.fps = count
                self.bitrateMbps = mbps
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
        sendFramed(pkt)
    }

    func requestKeyframeThrottled(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastIdrRequestTime) < 0.25 {
            return
        }
        lastIdrRequestTime = now
        sendFramed(RCProtocol.buildRequestIDR(sessionId: sessionId))
    }

    private func sendFramed(_ payload: Data) {
        var framed = Data(capacity: 4 + payload.count)
        framed.appendLE(UInt32(payload.count))
        framed.append(payload)
        txQueue.async { [weak self] in
            self?.connection?.send(content: framed, completion: .idempotent)
        }
    }

    // MARK: - Sub-Millisecond Binary Input Senders

    func sendMouseAbs(nx: Float, ny: Float, monitor: UInt8 = 1) {
        sendFramed(RCProtocol.buildMouseAbs(sessionId: sessionId, monitor: monitor, nx: nx, ny: ny))
    }

    func sendMouseRel(dx: Float, dy: Float) {
        sendFramed(RCProtocol.buildMouseRel(sessionId: sessionId, dx: dx, dy: dy))
    }

    func sendMouseButton(_ button: MouseButton, action: MouseAction, nx: Float = -1, ny: Float = -1, monitor: UInt8 = 1) {
        sendFramed(RCProtocol.buildMouseButton(sessionId: sessionId, monitor: monitor, button: button, action: action, nx: nx, ny: ny))
    }

    func sendMouseWheel(dx: Float, dy: Float) {
        sendFramed(RCProtocol.buildMouseWheel(sessionId: sessionId, dx: dx, dy: dy))
    }

    func sendKey(vk: UInt16, action: KeyAction = .tap) {
        sendFramed(RCProtocol.buildKey(sessionId: sessionId, action: action, vk: vk))
    }

    func sendHotkey(_ vks: [UInt16]) {
        sendFramed(RCProtocol.buildHotkey(sessionId: sessionId, vks: vks))
    }

    func sendUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        sendFramed(RCProtocol.buildUnicodeText(sessionId: sessionId, text: text))
    }

    // MARK: - High-Throughput 256KB Pipelined Chunk Reader

    private func readNextChunk() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.bytesInWindow += Int64(data.count)
                self.rxBuffer.append(data)
                self.drainCompleteFrames()
            }
            if isComplete || error != nil {
                self.connection?.cancel()
                return
            }
            if !self.stopped {
                self.readNextChunk()
            }
        }
    }

    private func drainCompleteFrames() {
        while rxBuffer.count - rxReadOffset >= 4 {
            let msgLen = Int(rxBuffer.readLE(UInt32.self, at: rxReadOffset))
            if msgLen <= 0 || msgLen > 6_000_000 {
                // Framing desync safety
                connection?.cancel()
                return
            }
            let totalNeeded = 4 + msgLen
            guard rxBuffer.count - rxReadOffset >= totalNeeded else {
                break
            }
            let bodyStart = rxReadOffset + 4
            let bodyEnd = bodyStart + msgLen
            let msg = rxBuffer.subdata(in: bodyStart..<bodyEnd)
            rxReadOffset = bodyEnd
            handleMessage(msg)
        }

        // Compact buffer periodically in O(1) amortized time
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

    private func handleMessage(_ data: Data) {
        guard let first = data.first else { return }

        if first == RCPacketType.pong.rawValue, data.count >= 11 {
            let echoedUs = data.readLE(UInt64.self, at: 1)
            let srvFpsX10 = Int(data.readLE(UInt16.self, at: 9))
            let nowUs = UInt64(CFAbsoluteTimeGetCurrent() * 1_000_000)
            let rtt = nowUs >= echoedUs ? max(1, Int((nowUs - echoedUs) / 1000)) : 1
            DispatchQueue.main.async {
                self.rttMs = rtt
                self.serverFps = srvFpsX10 / 10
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

        // Complete zero-drop video frame: [1B 0x03][1B flags][2B w][2B h][8B pts_us][AVCC/HVCC bytes]
        if first == RCPacketType.videoFrame.rawValue, data.count > 14 {
            let flags = data[1]
            let isKey = (flags & 1) != 0
            let isHEVC = (flags & 2) != 0
            let w = Int(data.readLE(UInt16.self, at: 2))
            let h = Int(data.readLE(UInt16.self, at: 4))
            let ptsUs = data.readLE(UInt64.self, at: 6)
            let payload = data.subdata(in: 14..<data.count)

            framesInWindow += 1
            renderer.enqueueFrame(data: payload, isKeyframe: isKey, ptsUs: ptsUs)

            if videoWidth != w || videoHeight != h {
                DispatchQueue.main.async {
                    self.videoWidth = w
                    self.videoHeight = h
                    self.activeCodecLabel = isHEVC ? "HEVC" : "H.264"
                }
            }
        }
    }
}
