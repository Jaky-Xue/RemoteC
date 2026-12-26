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
    let autoScene: Bool
}

private let streamPresets: [StreamPreset] = [
    StreamPreset(
        id: "smart",
        title: "智能分档 (推荐)",
        subtitle: "局域网 2240p·120Hz / 外网 1920p·90Hz",
        badge: "AUTO",
        codec: .hevc,
        maxWidth: 2240,
        fps: 120,
        quality: 88,
        autoScene: true
    ),
    StreamPreset(
        id: "ultra",
        title: "原生 2.8K 极清",
        subtitle: "点对点文字锐利 · 适合强信号 Wi-Fi",
        badge: "2.8K",
        codec: .hevc,
        maxWidth: 0,
        fps: 120,
        quality: 90,
        autoScene: false
    ),
    StreamPreset(
        id: "gaming",
        title: "电竞 1080P·120Hz",
        subtitle: "最低延迟 · 校园网与 5G 均稳如泰山",
        badge: "120Hz",
        codec: .hevc,
        maxWidth: 1920,
        fps: 120,
        quality: 86,
        autoScene: false
    ),
]

struct ConnectView: View {
    @ObservedObject var appState: AppViewModel
    @ObservedObject private var hostStore: SavedHostStore

    @AppStorage("rc_host") private var lanIP = "10.110.163.80"
    @AppStorage("rc_tailscale_ip") private var tailscaleIP = "100.115.207.36"
    @AppStorage("rc_port") private var portText = "8765"
    @AppStorage("rc_pin") private var pin = ""
    @AppStorage("rc_https") private var useHTTPS = true
    @AppStorage("rc_codec") private var codecRaw = VideoCodecChoice.hevc.rawValue
    @AppStorage("rc_max_width") private var maxWidth = 2240
    @AppStorage("rc_fps") private var fps = 120
    @AppStorage("rc_quality") private var quality = 88
    @AppStorage("rc_auto_scene") private var autoSceneProfile = true
    @AppStorage("rc_route_mode") private var routeModeRaw = RouteModeChoice.auto.rawValue

    private var routeMode: RouteModeChoice {
        RouteModeChoice(rawValue: routeModeRaw) ?? .auto
    }

    @StateObject private var discovery = LANDiscoveryClient()
    @State private var showPin = false
    @State private var showAdvanced = false
    @State private var showQRScanner = false

    init(appState: AppViewModel) {
        self.appState = appState
        self._hostStore = ObservedObject(wrappedValue: appState.hostStore)
    }

    private var codec: VideoCodecChoice {
        VideoCodecChoice(rawValue: codecRaw) ?? .hevc
    }

    private var activePresetId: String? {
        if autoSceneProfile { return "smart" }
        return streamPresets.first(where: { !$0.autoScene && $0.maxWidth == maxWidth && $0.fps == fps && $0.codec == codec })?.id
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 820

            ZStack {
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
                                    .frame(maxWidth: 450, alignment: .leading)

                                connectFormCard
                                    .frame(maxWidth: 480)
                            }
                            .padding(.horizontal, 44)
                            .padding(.vertical, 36)
                            .frame(minHeight: geo.size.height)
                        } else {
                            VStack(spacing: 26) {
                                compactBrandHeader
                                if !hostStore.hosts.isEmpty {
                                    savedHostsSection
                                        .frame(maxWidth: 500)
                                }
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
        .onAppear {
            discovery.start()
            hostStore.probeAll()
        }
        .onDisappear {
            discovery.stop()
        }
        .sheet(isPresented: $showQRScanner) {
            QRScannerSheet { qr in
                if !qr.host.isEmpty { lanIP = qr.host }
                if !qr.tailscaleIP.isEmpty { tailscaleIP = qr.tailscaleIP }
                portText = String(qr.port)
                useHTTPS = qr.useHTTPS
                if let scannedPin = qr.pin, !scannedPin.isEmpty {
                    pin = scannedPin
                    Task {
                        await appState.connectSmart(
                            lanIP: qr.host,
                            tailscaleIP: qr.tailscaleIP,
                            deviceNameHint: qr.deviceName,
                            port: qr.port,
                            pin: scannedPin,
                            useHTTPS: qr.useHTTPS,
                            codec: codec,
                            maxWidth: maxWidth,
                            fps: fps,
                            quality: quality,
                            autoSceneProfile: autoSceneProfile
                        )
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Wide iPad Left Showcase Column (with Moonlight Saved Hosts!)

    private var brandShowcaseColumn: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 18) {
                Image("BrandIcon")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 76, height: 76)
                    .shadow(color: RCTheme.brandEnd.opacity(0.55), radius: 22, x: 0, y: 10)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("RemoteC")
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("v3.0")
                            .font(.system(size: 11, weight: .heavy))
                            .tracking(0.8)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RCTheme.brandGradient, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Text("局域网 + Tailscale 双路竞速 · 120Hz 原生串流")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.68))
                }
            }

            if !hostStore.hosts.isEmpty {
                savedHostsSection
            } else {
                VStack(spacing: 12) {
                    featureRow(
                        icon: "bolt.horizontal.fill",
                        title: "局域网 + Tailscale 自动竞速切换",
                        detail: "扫码一次同时绑定局域网与 Tailscale，出门切 5G 自动走 Tailscale 专线"
                    )
                    featureRow(
                        icon: "sparkles.tv.fill",
                        title: "秒开无黑屏 · UDP+FEC 电竞防抖",
                        detail: "常驻 DXGI 120Hz 显卡管线 + GF(256) Reed-Solomon 前向纠错，绝不中途卡顿重建"
                    )
                    featureRow(
                        icon: "waveform.circle.fill",
                        title: "192k 压缩音频 · 摄像头 · 文件互传",
                        detail: "8 倍低带宽压缩音频专为 5G/Tailscale 优化，内置锁屏远程解锁与精准触控板"
                    )
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("场景画质档位")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .tracking(0.5)

                presetStrip
            }
        }
    }

    // MARK: - Moonlight-Style Saved Hosts Grid (1-Tap Reconnect!)

    private var savedHostsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("已配对电脑（一点秒连）", systemImage: "laptopcomputer.and.ipad")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.white.opacity(0.76))
                Spacer()
                Button {
                    hostStore.probeAll()
                } label: {
                    Label("测速", systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(RCTheme.brandStart)
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 10) {
                ForEach(hostStore.hosts) { saved in
                    let probe = hostStore.probeResults[saved.id]
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(RCTheme.brandGradient)
                                .frame(width: 46, height: 46)
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text(saved.name)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)

                            HStack(spacing: 6) {
                                if !saved.lanIP.isEmpty {
                                    routeChip(label: "LAN", rtt: probe?.lanRttMs)
                                }
                                if !saved.tailscaleIP.isEmpty {
                                    routeChip(label: "Tailscale", rtt: probe?.tailscaleRttMs)
                                }
                            }
                        }

                        Spacer()

                        Button {
                            lanIP = saved.lanIP
                            tailscaleIP = saved.tailscaleIP
                            portText = String(saved.port)
                            pin = saved.pin
                            useHTTPS = saved.useHTTPS
                            Task {
                                await appState.connectSmart(
                                    lanIP: saved.lanIP,
                                    tailscaleIP: saved.tailscaleIP,
                                    deviceNameHint: saved.name,
                                    port: saved.port,
                                    pin: saved.pin,
                                    useHTTPS: saved.useHTTPS,
                                    codec: codec,
                                    maxWidth: maxWidth,
                                    fps: fps,
                                    quality: quality,
                                    autoSceneProfile: autoSceneProfile
                                )
                            }
                        } label: {
                            Text("连接")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(RCTheme.brandGradient, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .disabled(appState.isConnecting)

                        Button {
                            hostStore.remove(id: saved.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.38))
                                .padding(6)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(13)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 1))
                }
            }
        }
    }

    private func routeChip(label: String, rtt: Int?) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(rtt != nil ? Color.green : Color.gray.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(rtt != nil ? "\(label) \(rtt!)ms" : "\(label) 离线")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(rtt != nil ? Color.white.opacity(0.88) : Color.white.opacity(0.45))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.07), in: Capsule())
    }

    private var compactBrandHeader: some View {
        VStack(spacing: 14) {
            Image("BrandIcon")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 80, height: 80)
                .shadow(color: RCTheme.brandEnd.opacity(0.55), radius: 24, x: 0, y: 10)

            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Text("RemoteC")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("v3.0")
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RCTheme.brandGradient, in: Capsule())
                        .foregroundStyle(.white)
                }
                Text("局域网 + Tailscale 双路自动优选 · 120Hz 原生串流")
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
                        autoSceneProfile = preset.autoScene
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
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("新设备连接 / 扫码配对")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    Text("扫码自动绑定局域网 + Tailscale 双地址")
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

            // Automatic LAN Discovery bar
            if !discovery.hosts.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                        Text("局域网已发现 \(discovery.hosts.count) 台电脑（点击填入双地址）")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.green.opacity(0.92))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(discovery.hosts) { item in
                                let selected = lanIP == item.ip
                                Button {
                                    lanIP = item.ip
                                    if !item.tailscaleIP.isEmpty { tailscaleIP = item.tailscaleIP }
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
                                            Text(item.tailscaleIP.isEmpty ? item.ip : "\(item.ip) · TS")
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

            // Dual-Path IP Inputs: LAN IP + Port + Tailscale IP
            VStack(alignment: .leading, spacing: 8) {
                Text("局域网 IP 与端口")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.62))

                HStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi")
                            .foregroundStyle(RCTheme.brandStart)
                            .font(.subheadline)
                        TextField("10.110.163.80", text: $lanIP)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 13)
                    .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(RCTheme.hairline, lineWidth: 1))

                    TextField("8765", text: $portText)
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .keyboardType(.numberPad)
                        .frame(width: 76)
                        .padding(.vertical, 13)
                        .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(RCTheme.hairline, lineWidth: 1))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Tailscale 外网专线 IP（外出 5G 自动切换）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0.45, green: 0.80, blue: 1.0))

                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .foregroundStyle(.cyan)
                        .font(.subheadline)
                    TextField("100.115.207.36（选填，扫码自动填入）", text: $tailscaleIP)
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 13)
                .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Color.cyan.opacity(0.25), lineWidth: 1))
            }

            // 6-Digit PIN Field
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
                .padding(.horizontal, 13)
                .padding(.vertical, 13)
                .background(RCTheme.fieldSurface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(RCTheme.hairline, lineWidth: 1))
            }

            // Advanced toggle
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showAdvanced.toggle()
                }
            } label: {
                HStack {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(RCTheme.brandStart)
                    Text(autoSceneProfile ? "模式：智能场景分档 (局域网 2240p / 外网 1920p)" : "手动：\(codec == .hevc ? "HEVC" : "H.264") · \(maxWidth == 0 ? "原生 2.8K" : "\(maxWidth)p") · \(fps) FPS")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.78))
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.white.opacity(0.5))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.07), lineWidth: 1))
            }
            .buttonStyle(.plain)

            if showAdvanced {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("根据局域网/外网延迟自动选择最佳清晰度与帧率", isOn: $autoSceneProfile)
                        .font(.caption.weight(.medium))
                        .tint(RCTheme.brandStart)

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
                        Text("手动分辨率").font(.caption2).foregroundStyle(Color.white.opacity(0.55))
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

                    Toggle("启用 HTTPS TLS 加密鉴权", isOn: $useHTTPS)
                        .font(.caption.weight(.medium))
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

            // Route Selector: Auto Dual-Path / LAN Only / Tailscale Only
            Picker("连接路线", selection: $routeModeRaw) {
                ForEach(RouteModeChoice.allCases) { m in
                    Text(m.label).tag(m.rawValue)
                }
            }
            .pickerStyle(.segmented)

            // Primary CTA Button with live route-racing progress
            Button {
                let port = Int(portText) ?? 8765
                Task {
                    await appState.connectSmart(
                        lanIP: lanIP,
                        tailscaleIP: tailscaleIP,
                        port: port,
                        pin: pin,
                        useHTTPS: useHTTPS,
                        codec: codec,
                        maxWidth: maxWidth,
                        fps: fps,
                        quality: quality,
                        autoSceneProfile: autoSceneProfile,
                        routeMode: routeMode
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
                    Text(appState.isConnecting ? (appState.connectStage.isEmpty ? "正在智能选路连接..." : appState.connectStage) : "智能优选连接电脑")
                        .font(.system(size: 15.5, weight: .bold))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RCTheme.brandGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .foregroundStyle(.white)
                .shadow(color: RCTheme.brandEnd.opacity(0.45), radius: 18, x: 0, y: 8)
            }
            .disabled(appState.isConnecting || (lanIP.isEmpty && tailscaleIP.isEmpty) || pin.isEmpty)
            .opacity(appState.isConnecting || (lanIP.isEmpty && tailscaleIP.isEmpty) || pin.isEmpty ? 0.55 : 1.0)
        }
        .padding(24)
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
