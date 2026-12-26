import AVFoundation
import Foundation

/// Ultra-low-latency native WASAPI Loopback PCM audio player for iPadOS.
/// Streams live Int16 stereo PCM over /ws/audio into AVAudioEngine with strict
/// jitter-buffer capping (<= 4 buffers) so audio stays lip-synced to 120Hz video!
final class AudioStreamPlayer: ObservableObject {
    @Published var isPlaying = false
    @Published var statusText = "静音"

    private var api: RemoteAPIClient?
    private var wsTask: URLSessionWebSocketTask?
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var pcmFormat: AVAudioFormat?
    private var sampleRate: Double = 48000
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
        guard let task = client.makeWebSocket(path: "/ws/audio") else { return }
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
                    self.scheduleInt16PCM(raw)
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
            let sr = (obj["sample_rate"] as? Double) ?? Double(obj["sample_rate"] as? Int ?? 48000)
            let ch = UInt32(obj["channels"] as? Int ?? 2)
            setupEngine(sampleRate: sr, channels: ch)
            let dev = (obj["device_name"] as? String) ?? "电脑音频"
            DispatchQueue.main.async { self.statusText = dev }
        } else if type == "audio_error" {
            let msg = (obj["message"] as? String) ?? "电脑音频不可用"
            DispatchQueue.main.async { self.statusText = msg }
            stop()
        }
    }

    private func scheduleInt16PCM(_ data: Data) {
        if engine == nil {
            setupEngine(sampleRate: 48000, channels: 2)
        }
        guard let node = playerNode, let fmt = pcmFormat else { return }
        let ch = Int(fmt.channelCount)
        let frameCount = data.count / (2 * ch)
        guard frameCount > 0 else { return }

        // Drop stale packet if > 5 chunks already queued (caps audio latency < ~80ms!)
        lock.lock()
        let currentQueued = queuedBuffers
        lock.unlock()
        if currentQueued >= 5 {
            return
        }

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
