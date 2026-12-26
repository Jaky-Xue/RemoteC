import SwiftUI

private enum RCTheme {
    static let bgDeep = Color(red: 0.024, green: 0.039, blue: 0.075)
    static let cardSurface = Color(red: 0.055, green: 0.086, blue: 0.160)
    static let fieldSurface = Color.white.opacity(0.065)
    static let hairline = Color.white.opacity(0.10)
    static let brandStart = Color(red: 0.024, green: 0.529, blue: 0.996) // #0687FE
    static let brandEnd = Color(red: 0.000, green: 0.267, blue: 0.898)   // #0044E5
    static let brandGradient = LinearGradient(
        colors: [brandStart, brandEnd],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

private struct StreamPreset: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let badge: String
    let codec: VideoCodecChoice
    let maxWidth: Int
    let fps: Int
    let quality: Int
}

private let streamPresets: [StreamPreset] = [
    StreamPreset(
        id: "ultra",
        title: "原生 2.8K 极清",
        subtitle: "点对点文字锐利 · 120Hz 满帧",
        badge: "推荐",
        codec: .hevc,
        maxWidth: 0,
        fps: 120,
        quality: 88
    ),
    StreamPreset(
        id: "balanced",
        title: "1080P 超流畅",
        subtitle: "低带宽高刷 · 办公浏览丝滑",
        badge: "120Hz",
        codec: .hevc,
        maxWidth: 1920,
        fps: 120,
        quality: 84
    ),
    StreamPreset(
        id: "saver",
        title: "省流远程模式",
        subtitle: "适合异地 Tailscale / 弱网",
        badge: "60Hz",
        codec: .hevc,
        maxWidth: 1440,
        fps: 60,
        quality: 76
    ),
]

struct ConnectView: View {
    @ObservedObject var appState: AppViewModel

    @AppStorage("rc_host") private var host = "10.110.163.80"
    @AppStorage("rc_port") private var portText = "8765"
    @AppStorage("rc_pin") private var pin = ""
    @AppStorage("rc_https") private var useHTTPS = true
    @AppStorage("rc_codec") private var codecRaw = VideoCodecChoice.hevc.rawValue
    @AppStorage("rc_max_width") private var maxWidth = 0
    @AppStorage("rc_fps") private var fps = 120
    @AppStorage("rc_quality") private var quality = 88

    @StateObject private var discovery = LANDiscoveryClient()
    @State private var showPin = false
    @State private var showAdvanced = false
    @State private var showQRScanner = false

    private var codec: VideoCodecChoice {
        VideoCodecChoice(rawValue: codecRaw) ?? .hevc
    }

    private var activePresetId: String? {
        streamPresets.first(where: { $0.maxWidth == maxWidth && $0.fps == fps && $0.codec == codec })?.id
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 820

            ZStack {
                // Deep obsidian base + ambient cobalt studio glow echoing the RC icon
                RCTheme.bgDeep.ignoresSafeArea()

                RadialGradient(
                    colors: [RCTheme.brandStart.opacity(0.22), .clear],
                    center: .topLeading,
                    startRadius: 20,
                    endRadius: max(geo.size.width, geo.size.height) * 0.72
                )
                .ignoresSafeArea()

                RadialGradient(
                    colors: [RCTheme.brandEnd.opacity(0.18), .clear],
                    center: .bottomTrailing,
                    startRadius: 30,
                    endRadius: max(geo.size.width, geo.size.height) * 0.65
                )
                .ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    Group {
                        if isWide {
                            HStack(alignment: .center, spacing: 44) {
                                brandShowcaseColumn
                                    .frame(maxWidth: 440, alignment: .leading)

                                connectFormCard
                                    .frame(maxWidth: 470)
                            }
                            .padding(.horizontal, 44)
                            .padding(.vertical, 36)
                            .frame(minHeight: geo.size.height)
                        } else {
                            VStack(spacing: 28) {
                                compactBrandHeader
                                connectFormCard
                                    .frame(maxWidth: 500)
                                presetStrip
                                    .frame(maxWidth: 500)
                            }
                            .padding(.horizontal, 22)
                            .padding(.vertical, 32)
                            .frame(minHeight: geo.size.height)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
        .sheet(isPresented: $showQRScanner) {
            QRScannerSheet { qr in
                host = qr.host
                portText = String(qr.port)
                useHTTPS = qr.useHTTPS
                if let scannedPin = qr.pin, !scannedPin.isEmpty {
                    pin = scannedPin
                    Task {
                        await appState.connect(
                            host: qr.host,
                            port: qr.port,
                            pin: scannedPin,
                            useHTTPS: qr.useHTTPS,
                            codec: codec,
                            maxWidth: maxWidth,
                            fps: fps,
                            quality: quality
                        )
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Wide iPad Left Showcase Column

    private var brandShowcaseColumn: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(spacing: 18) {
                Image("BrandIcon")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 78, height: 78)
                    .shadow(color: RCTheme.brandEnd.opacity(0.55), radius: 22, x: 0, y: 10)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("RemoteC")
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("PRO")
                            .font(.system(size: 11, weight: .heavy))
                            .tracking(0.8)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RCTheme.brandGradient, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Text("iPadOS 原生 120Hz 极速远程桌面")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.68))
                }
            }

            // Feature highlights
            VStack(spacing: 12) {
                featureRow(
                    icon: "bolt.horizontal.fill",
                    title: "电竞级 UDP+FEC 纠错双通道",
                    detail: "参考 Moonlight/Sunshine：GF(256) Reed-Solomon 前向纠错，Wi-Fi 丢包 0 卡顿"
                )
                featureRow(
                    icon: "sparkles.tv.fill",
                    title: "秒开无黑屏 · 120Hz ProMotion",
                    detail: "C++ BGRA 直采 + AMD VCN NV12 硬件编码 + 自适应动态码率 (ABR)"
                )
                featureRow(
                    icon: "qrcode.viewfinder",
                    title: "扫码秒连 + 局域网自动发现",
                    detail: "对准电脑端二维码 0.2 秒自动填入 IP/PIN 并直连，支持音频/摄像头/文件互传"
                )
            }

            // Quick Quality Presets
            VStack(alignment: .leading, spacing: 10) {
                Text("快捷画质预设")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .tracking(0.5)

                presetStrip
            }
        }
    }

    private var compactBrandHeader: some View {
        VStack(spacing: 14) {
            Image("BrandIcon")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 82, height: 82)
                .shadow(color: RCTheme.brandEnd.opacity(0.55), radius: 24, x: 0, y: 10)

            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Text("RemoteC")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("120Hz")
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RCTheme.brandGradient, in: Capsule())
                        .foregroundStyle(.white)
                }
                Text("原生零丢包通道 · Apple 硬件解码直出")
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.62))
            }
        }
    }

    private func featureRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(RCTheme.brandStart)
                .frame(width: 36, height: 36)
                .background(RCTheme.brandStart.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(RCTheme.brandStart.opacity(0.25), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.58))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.06), lineWidth: 1)
        )
    }

    private var presetStrip: some View {
        HStack(spacing: 10) {
            ForEach(streamPresets) { preset in
                let selected = activePresetId == preset.id
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        codecRaw = preset.codec.rawValue
                        maxWidth = preset.maxWidth
                        fps = preset.fps
                        quality = preset.quality
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(preset.badge)
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    selected ? Color.white.opacity(0.22) : RCTheme.brandStart.opacity(0.18),
                                    in: Capsule()
                                )
                                .foregroundStyle(selected ? .white : Color(red: 0.48, green: 0.78, blue: 1.0))
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                            }
                        }
                        Text(preset.title)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(preset.subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(selected ? Color.white.opacity(0.84) : Color.white.opacity(0.54))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        selected
                            ? AnyShapeStyle(RCTheme.brandGradient)
                            : AnyShapeStyle(Color.white.opacity(0.045)),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(selected ? Color.white.opacity(0.28) : RCTheme.hairline, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Right Glassmorphic Connection Card

    private var connectFormCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("连接到 Windows 电脑")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    Text("扫码秒连，或点击下方自动发现的局域网电脑")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.58))
                }
                Spacer()
                Button {
                    showQRScanner = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 14, weight: .bold))
                        Text("扫码秒连")
                            .font(.caption.weight(.bold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RCTheme.brandGradient, in: Capsule())
                    .foregroundStyle(.white)
                    .shadow(color: RCTheme.brandEnd.opacity(0.4), radius: 10, x: 0, y: 4)
                }
                .buttonStyle(.plain)
            }

            // Moonlight-style automatic LAN PC Discovery bar
            if !discovery.hosts.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                        Text("局域网已发现 \(discovery.hosts.count) 台电脑（点击填入）")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.green.opacity(0.92))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(discovery.hosts) { item in
                                let selected = host == item.ip
                                Button {
                                    host = item.ip
                                    portText = String(item.httpPort)
                                    useHTTPS = item.useHTTPS
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "desktopcomputer")
                                            .foregroundStyle(RCTheme.brandStart)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.deviceName)
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                            Text(item.ip)
                                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                                .foregroundStyle(Color.white.opacity(0.65))
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(
                                        selected ? RCTheme.brandStart.opacity(0.24) : Color.white.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(selected ? RCTheme.brandStart : RCTheme.hairline, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // Host IP + Port
            VStack(alignment: .leading, spacing: 8) {
                Text("电脑 IP 与端口")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.62))

                HStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "network")
                            .foregroundStyle(RCTheme.brandStart)
                            .font(.subheadline)
                        TextField("10.110.163.80", text: $host)
                            .font(.system(size: 16, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(RCTheme.hairline, lineWidth: 1))

                    TextField("8765", text: $portText)
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .keyboardType(.numberPad)
                        .frame(width: 78)
                        .padding(.vertical, 14)
                        .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(RCTheme.hairline, lineWidth: 1))
                }
            }

            // 6-Digit PIN Field with visibility toggle
            VStack(alignment: .leading, spacing: 8) {
                Text("访问 PIN 密码")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.62))

                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(RCTheme.brandStart)
                        .font(.subheadline)

                    Group {
                        if showPin {
                            TextField("输入 6 位 PIN", text: $pin)
                        } else {
                            SecureField("输入 6 位 PIN", text: $pin)
                        }
                    }
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    Button {
                        showPin.toggle()
                    } label: {
                        Image(systemName: showPin ? "eye.slash.fill" : "eye.fill")
                            .foregroundStyle(Color.white.opacity(0.5))
                            .font(.subheadline)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(RCTheme.hairline, lineWidth: 1))
            }

            // Active stream summary pill + Advanced toggle
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showAdvanced.toggle()
                }
            } label: {
                HStack {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(RCTheme.brandStart)
                    Text("当前参数：\(codec == .hevc ? "HEVC" : "H.264") · \(maxWidth == 0 ? "原生 2.8K" : "\(maxWidth)p") · \(fps) FPS")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.78))
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.white.opacity(0.5))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
            }
            .buttonStyle(.plain)

            if showAdvanced {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("硬件编码格式").font(.caption2).foregroundStyle(Color.white.opacity(0.55))
                        Picker("编码", selection: $codecRaw) {
                            ForEach(VideoCodecChoice.allCases) { item in
                                Text(item.label).tag(item.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("输出分辨率").font(.caption2).foregroundStyle(Color.white.opacity(0.55))
                        Picker("分辨率", selection: $maxWidth) {
                            Text("原生 2.8K").tag(0)
                            Text("2240").tag(2240)
                            Text("1920").tag(1920)
                            Text("1440").tag(1440)
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("刷新率上限").font(.caption2).foregroundStyle(Color.white.opacity(0.55))
                        Picker("帧率", selection: $fps) {
                            Text("60 FPS").tag(60)
                            Text("90 FPS").tag(90)
                            Text("120 FPS").tag(120)
                        }
                        .pickerStyle(.segmented)
                    }

                    Toggle(isOn: $useHTTPS) {
                        Text("启用 HTTPS TLS 加密鉴权")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.white.opacity(0.82))
                    }
                    .tint(RCTheme.brandStart)
                }
                .padding(14)
                .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let err = appState.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(err)
                        .font(.footnote.weight(.medium))
                }
                .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.red.opacity(0.28), lineWidth: 1))
            }

            // Primary CTA Button
            Button {
                let port = Int(portText) ?? 8765
                Task {
                    await appState.connect(
                        host: host,
                        port: port,
                        pin: pin,
                        useHTTPS: useHTTPS,
                        codec: codec,
                        maxWidth: maxWidth,
                        fps: fps,
                        quality: quality
                    )
                }
            } label: {
                HStack(spacing: 10) {
                    if appState.isConnecting {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 15, weight: .bold))
                    }
                    Text(appState.isConnecting ? "正在建立极速通道..." : "立即连接电脑")
                        .font(.system(size: 16, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RCTheme.brandGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .foregroundStyle(.white)
                .shadow(color: RCTheme.brandEnd.opacity(0.45), radius: 18, x: 0, y: 8)
            }
            .disabled(appState.isConnecting || host.isEmpty || pin.isEmpty)
            .opacity(appState.isConnecting || host.isEmpty || pin.isEmpty ? 0.55 : 1.0)
        }
        .padding(26)
        .background(
            RCTheme.cardSurface.opacity(0.88),
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.18), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.48), radius: 36, x: 0, y: 20)
    }
}
