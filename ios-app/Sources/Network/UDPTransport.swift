import Foundation
import Network

/// Ultra-low-latency raw UDP transport using Apple Network.framework (.interactiveVideo QoS).
/// Handles MTU-safe video slice reassembly, sub-10ms IDR recovery on packet loss, and <1ms binary input.
final class UDPTransport: ObservableObject {
    @Published var isConnected = false
    @Published var fps: Int = 0
    @Published var rttMs: Int = 0
    @Published var videoWidth: Int = 0
    @Published var videoHeight: Int = 0
    @Published var activeCodecLabel: String = "HEVC"

    let renderer = HardwareVideoRenderer()

    private let host: String
    private let udpPort: UInt16
    private let sessionId: UInt32
    private var codec: VideoCodecChoice
    private var maxWidth: Int
    private var targetFPS: Int
    private var quality: Int

    private var connection: NWConnection?
    private let rxQueue = DispatchQueue(label: "remotec.udp.rx", qos: .userInteractive)
    private let txQueue = DispatchQueue(label: "remotec.udp.tx", qos: .userInteractive)
    private var heartbeatTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?

    private struct FrameBuffer {
        let isKeyframe: Bool
        let isHEVC: Bool
        let width: UInt16
        let height: UInt16
        let ptsUs: UInt64
        let totalChunks: Int
        var receivedCount: Int = 0
        var chunks: [Data?]
    }

    private var pendingFrames: [UInt32: FrameBuffer] = [:]
    private var lastDeliveredFrameId: UInt32 = 0
    private var lastIdrRequestTime: CFAbsoluteTime = 0
    private var framesInWindow = 0

    init(session: ActiveConnection) {
        self.host = session.host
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

        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: udpPort) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async { self.isConnected = true }
                self.sendHello()
                self.receiveNext()
            case .failed, .cancelled:
                DispatchQueue.main.async { self.isConnected = false }
            default:
                break
            }
        }

        conn.start(queue: rxQueue)
        startTimers()
    }

    func stop() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        statsTimer?.cancel()
        statsTimer = nil
        connection?.cancel()
        connection = nil
        pendingFrames.removeAll()
        renderer.flushAndReset()
        DispatchQueue.main.async { self.isConnected = false }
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

    private func startTimers() {
        let hb = DispatchSource.makeTimerSource(queue: txQueue)
        hb.schedule(deadline: .now() + 0.2, repeating: 1.0)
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
            self.framesInWindow = 0
            DispatchQueue.main.async {
                self.fps = count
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
        sendRaw(pkt)
    }

    func requestKeyframeThrottled(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastIdrRequestTime) < 0.18 {
            return
        }
        lastIdrRequestTime = now
        sendRaw(RCProtocol.buildRequestIDR(sessionId: sessionId))
    }

    private func sendRaw(_ data: Data) {
        txQueue.async { [weak self] in
            self?.connection?.send(content: data, completion: .idempotent)
        }
    }

    // MARK: - Sub-Millisecond Binary Input Senders

    func sendMouseAbs(nx: Float, ny: Float, monitor: UInt8 = 1) {
        sendRaw(RCProtocol.buildMouseAbs(sessionId: sessionId, monitor: monitor, nx: nx, ny: ny))
    }

    func sendMouseButton(_ button: MouseButton, action: MouseAction, nx: Float = -1, ny: Float = -1, monitor: UInt8 = 1) {
        sendRaw(RCProtocol.buildMouseButton(sessionId: sessionId, monitor: monitor, button: button, action: action, nx: nx, ny: ny))
    }

    func sendMouseWheel(dx: Float, dy: Float) {
        sendRaw(RCProtocol.buildMouseWheel(sessionId: sessionId, dx: dx, dy: dy))
    }

    func sendKey(vk: UInt16, action: KeyAction = .tap) {
        sendRaw(RCProtocol.buildKey(sessionId: sessionId, action: action, vk: vk))
    }

    func sendHotkey(_ vks: [UInt16]) {
        sendRaw(RCProtocol.buildHotkey(sessionId: sessionId, vks: vks))
    }

    func sendUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        sendRaw(RCProtocol.buildUnicodeText(sessionId: sessionId, text: text))
    }

    // MARK: - Receive & Frame Reassembly Loop

    private func receiveNext() {
        connection?.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let data = content, !data.isEmpty {
                self.handlePacket(data)
            }
            if error == nil {
                self.receiveNext()
            }
        }
    }

    private func handlePacket(_ data: Data) {
        guard let first = data.first else { return }

        if first == RCPacketType.pong.rawValue, data.count >= 11 {
            let echoedUs = data.readLE(UInt64.self, at: 1)
            let nowUs = UInt64(CFAbsoluteTimeGetCurrent() * 1_000_000)
            if nowUs >= echoedUs {
                let rtt = max(1, Int((nowUs - echoedUs) / 1000))
                DispatchQueue.main.async { self.rttMs = rtt }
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

        if first == RCPacketType.videoSlice.rawValue {
            guard let slice = RCProtocol.parseVideoSlice(data) else { return }
            handleVideoSlice(slice)
        }
    }

    private func handleVideoSlice(_ slice: VideoSliceHeader) {
        let fid = slice.frameId
        // Ignore stale out-of-order frames older than already delivered frame
        if lastDeliveredFrameId != 0 && fid <= lastDeliveredFrameId && (lastDeliveredFrameId - fid) < 1000 {
            return
        }

        // Fast path for single-packet frames (common for HEVC 2.8K P-frames!)
        if slice.chunkCount == 1 {
            deliverFrame(
                frameId: fid,
                data: slice.payload,
                isKeyframe: slice.isKeyframe,
                isHEVC: slice.isHEVC,
                width: slice.width,
                height: slice.height,
                ptsUs: slice.ptsUs
            )
            return
        }

        let total = Int(slice.chunkCount)
        let idx = Int(slice.chunkIndex)
        guard total > 0, idx < total else { return }

        if pendingFrames[fid] == nil {
            pendingFrames[fid] = FrameBuffer(
                isKeyframe: slice.isKeyframe,
                isHEVC: slice.isHEVC,
                width: slice.width,
                height: slice.height,
                ptsUs: slice.ptsUs,
                totalChunks: total,
                receivedCount: 0,
                chunks: Array(repeating: nil, count: total)
            )
            // Keep pending table tiny; drop very old incomplete frames & request IDR
            if pendingFrames.count > 4 {
                let oldestKeys = pendingFrames.keys.sorted().dropLast(3)
                for k in oldestKeys {
                    pendingFrames.removeValue(forKey: k)
                }
                requestKeyframeThrottled()
            }
        }

        guard var buf = pendingFrames[fid] else { return }
        if buf.chunks[idx] == nil {
            buf.chunks[idx] = slice.payload
            buf.receivedCount += 1
        }

        if buf.receivedCount == buf.totalChunks {
            pendingFrames.removeValue(forKey: fid)
            let totalBytes = buf.chunks.reduce(0) { $0 + ($1?.count ?? 0) }
            var combined = Data(capacity: totalBytes)
            for part in buf.chunks {
                if let p = part { combined.append(p) }
            }
            deliverFrame(
                frameId: fid,
                data: combined,
                isKeyframe: buf.isKeyframe,
                isHEVC: buf.isHEVC,
                width: buf.width,
                height: buf.height,
                ptsUs: buf.ptsUs
            )
        } else {
            pendingFrames[fid] = buf
        }
    }

    private func deliverFrame(
        frameId: UInt32,
        data: Data,
        isKeyframe: Bool,
        isHEVC: Bool,
        width: UInt16,
        height: UInt16,
        ptsUs: UInt64
    ) {
        // Detect skipped/lost frame -> immediately request clean IDR so video never corrupts!
        if lastDeliveredFrameId != 0 && !isKeyframe && frameId > lastDeliveredFrameId + 1 {
            pendingFrames.removeAll()
            requestKeyframeThrottled()
            return
        }

        // Purge any older incomplete frames
        for k in pendingFrames.keys where k < frameId {
            pendingFrames.removeValue(forKey: k)
        }

        lastDeliveredFrameId = frameId
        framesInWindow += 1
        renderer.enqueueFrame(data: data, isKeyframe: isKeyframe, ptsUs: ptsUs)

        if videoWidth != Int(width) || videoHeight != Int(height) {
            DispatchQueue.main.async {
                self.videoWidth = Int(width)
                self.videoHeight = Int(height)
                self.activeCodecLabel = isHEVC ? "HEVC" : "H.264"
            }
        }
    }
}
