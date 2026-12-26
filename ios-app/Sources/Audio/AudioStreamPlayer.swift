import AVFoundation
import Foundation

/// Ultra-low-latency WASAPI Loopback audio player supporting 8x-compressed Stereo IMA-ADPCM (~192 kbps)
/// for smooth crystal-clear audio over Tailscale 4G/5G without starving video bandwidth!
final class AudioStreamPlayer: ObservableObject {
    @Published var isPlaying = false
    @Published var statusText = "静音"

    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8,
    ]
    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]

    private var api: RemoteAPIClient?
    private var wsTask: URLSessionWebSocketTask?
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var pcmFormat: AVAudioFormat?
    private var useADPCM = true
    private var sampleRate: Double = 24000
    private var channels: UInt32 = 2
    private var queuedBuffers = 0
    private let lock = NSLock()
    private var stopped = true

    func toggle(connection: ActiveConnection) {
        if isPlaying {
            stop()
        } else {
            start(connection: connection)
        }
    }

    func start(connection: ActiveConnection) {
        stop()
        stopped = false

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
        } catch {
            DispatchQueue.main.async { self.statusText = "音频初始化失败" }
            return
        }

        let client = RemoteAPIClient(connection: connection)
        self.api = client
        guard let task = client.makeWebSocket(
            path: "/ws/audio",
            queryItems: [URLQueryItem(name: "codec", value: "adpcm")]
        ) else { return }
        self.wsTask = task
        task.resume()

        DispatchQueue.main.async {
            self.isPlaying = true
            self.statusText = "音频连接中..."
        }
        receiveLoop()
    }

    func stop() {
        stopped = true
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        pcmFormat = nil
        lock.lock()
        queuedBuffers = 0
        lock.unlock()
        DispatchQueue.main.async {
            self.isPlaying = false
            self.statusText = "已静音"
        }
    }

    private func setupEngine(sampleRate: Double, channels: UInt32) {
        playerNode?.stop()
        engine?.stop()
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let ch = max(1, min(2, channels))
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: ch, interleaved: false) else {
            return
        }
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        do {
            try eng.start()
            node.play()
            self.engine = eng
            self.playerNode = node
            self.pcmFormat = fmt
            self.sampleRate = sampleRate
            self.channels = ch
        } catch {
            DispatchQueue.main.async { self.statusText = "音频引擎异常" }
        }
    }

    private func receiveLoop() {
        wsTask?.receive { [weak self] result in
            guard let self, !self.stopped else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let txt):
                    self.handleControlJSON(txt)
                case .data(let raw):
                    if self.useADPCM {
                        self.scheduleStereoADPCM(raw)
                    } else {
                        self.scheduleInt16PCM(raw)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop()
            case .failure:
                self.stop()
            }
        }
    }

    private func handleControlJSON(_ txt: String) {
        guard let data = txt.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if type == "audio_format" {
            let codec = (obj["codec"] as? String)?.lowercased() ?? "pcm"
            useADPCM = (codec == "adpcm")
            let sr = (obj["sample_rate"] as? Double) ?? Double(obj["sample_rate"] as? Int ?? (useADPCM ? 24000 : 48000))
            let ch = UInt32(obj["channels"] as? Int ?? 2)
            setupEngine(sampleRate: sr, channels: ch)
            let dev = (obj["device_name"] as? String) ?? "电脑音频"
            let modeLabel = useADPCM ? "ADPCM 192k" : "PCM"
            DispatchQueue.main.async { self.statusText = "\(dev) (\(modeLabel))" }
        } else if type == "audio_error" {
            let msg = (obj["message"] as? String) ?? "电脑音频不可用"
            DispatchQueue.main.async { self.statusText = msg }
            stop()
        }
    }

    @inline(__always)
    private static func decodeNibble(_ nibble: Int, pred: inout Int, idx: inout Int) -> Float {
        let step = stepTable[idx]
        var diff = step >> 3
        if (nibble & 4) != 0 { diff += step }
        if (nibble & 2) != 0 { diff += step >> 1 }
        if (nibble & 1) != 0 { diff += step >> 2 }
        if (nibble & 8) != 0 {
            pred -= diff
        } else {
            pred += diff
        }
        if pred > 32767 { pred = 32767 }
        else if pred < -32768 { pred = -32768 }
        idx += indexTable[nibble & 0x0F]
        if idx < 0 { idx = 0 }
        else if idx > 88 { idx = 88 }
        return Float(pred) / 32768.0
    }

    private func scheduleStereoADPCM(_ data: Data) {
        guard data.count > 8 else { return }
        if engine == nil {
            setupEngine(sampleRate: sampleRate, channels: 2)
        }
        guard let node = playerNode, let fmt = pcmFormat, fmt.channelCount == 2 else { return }

        lock.lock()
        let currentQueued = queuedBuffers
        lock.unlock()
        if currentQueued >= 5 { return }

        let nibbleCount = data.count - 8
        let frameCount = 1 + nibbleCount
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frameCount)) else { return }
        buf.frameLength = AVAudioFrameCount(frameCount)
        guard let floatChannels = buf.floatChannelData else { return }

        let leftOut = floatChannels[0]
        let rightOut = floatChannels[1]

        var predL = Int(Int16(bitPattern: data.readLE(UInt16.self, at: 0)))
        var idxL = min(88, Int(data[2]))
        var predR = Int(Int16(bitPattern: data.readLE(UInt16.self, at: 4)))
        var idxR = min(88, Int(data[6]))

        leftOut[0] = Float(predL) / 32768.0
        rightOut[0] = Float(predR) / 32768.0

        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<nibbleCount {
                let packed = Int(ptr[8 + i])
                leftOut[1 + i] = Self.decodeNibble(packed & 0x0F, pred: &predL, idx: &idxL)
                rightOut[1 + i] = Self.decodeNibble((packed >> 4) & 0x0F, pred: &predR, idx: &idxR)
            }
        }

        enqueueBuffer(buf, on: node)
    }

    private func scheduleInt16PCM(_ data: Data) {
        if engine == nil {
            setupEngine(sampleRate: 48000, channels: 2)
        }
        guard let node = playerNode, let fmt = pcmFormat else { return }
        let ch = Int(fmt.channelCount)
        let frameCount = data.count / (2 * ch)
        guard frameCount > 0 else { return }

        lock.lock()
        let currentQueued = queuedBuffers
        lock.unlock()
        if currentQueued >= 5 { return }

        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frameCount)) else { return }
        buf.frameLength = AVAudioFrameCount(frameCount)
        guard let floatChannels = buf.floatChannelData else { return }

        data.withUnsafeBytes { rawBuf in
            guard let i16 = rawBuf.bindMemory(to: Int16.self).baseAddress else { return }
            let scale: Float = 1.0 / 32768.0
            if ch == 2 {
                let left = floatChannels[0]
                let right = floatChannels[1]
                for i in 0..<frameCount {
                    left[i] = Float(i16[i * 2]) * scale
                    right[i] = Float(i16[i * 2 + 1]) * scale
                }
            } else {
                let mono = floatChannels[0]
                for i in 0..<frameCount {
                    mono[i] = Float(i16[i]) * scale
                }
            }
        }
        enqueueBuffer(buf, on: node)
    }

    private func enqueueBuffer(_ buf: AVAudioPCMBuffer, on node: AVAudioPlayerNode) {
        lock.lock()
        queuedBuffers += 1
        lock.unlock()

        node.scheduleBuffer(buf, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.queuedBuffers = max(0, self.queuedBuffers - 1)
            self.lock.unlock()
        }
    }
}
