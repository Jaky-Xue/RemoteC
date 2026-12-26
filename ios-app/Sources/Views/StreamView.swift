import SwiftUI

private enum StreamUITheme {
    static let glassDark = Color(red: 0.045, green: 0.068, blue: 0.130).opacity(0.84)
    static let cardDark = Color(red: 0.075, green: 0.108, blue: 0.195)
    static let sheetBg = Color(red: 0.032, green: 0.048, blue: 0.095)
    static let brandStart = Color(red: 0.024, green: 0.529, blue: 0.996)
    static let brandEnd = Color(red: 0.000, green: 0.267, blue: 0.898)
    static let brandGradient = LinearGradient(
        colors: [brandStart, brandEnd],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

struct StreamView: View {
    let session: ActiveConnection
    let onRequestFailover: () -> Void
    let onDisconnect: () -> Void

    @StateObject private var transport: UDPTransport
    @StateObject private var audioPlayer = AudioStreamPlayer()

    @State private var dockCollapsed = false
    @State private var showTelemetryHUD = false
    @State private var singleFingerMode: SingleFingerMode = .drag
    @State private var showKeyboard = false
    @State private var showShortcuts = false
    @State private var showCamera = false
    @State private var showSystemControls = false
    @State private var showFileManager = false
    @State private var showSettings = false

    @State private var zoomScale: CGFloat = 1.0
    @State private var resetZoomTrigger = 0
    @State private var naturalScroll = true
    @State private var scrollSensitivity: CGFloat = 1.6

    @State private var selectedCodec: VideoCodecChoice
    @State private var selectedMaxWidth: Int
    @State private var selectedFPS: Int
    @State private var selectedQuality: Int
    @State private var transportPref: TransportPreference = .autoUDPFEC
    @State private var fecPercent: Int = 22
    @State private var bitrateMbps: Int = 0 // 0 = auto

    @State private var toastText: String?

    init(session: ActiveConnection, onRequestFailover: @escaping () -> Void, onDisconnect: @escaping () -> Void) {
        self.session = session
        self.onRequestFailover = onRequestFailover
        self.onDisconnect = onDisconnect
        _transport = StateObject(wrappedValue: UDPTransport(session: session))
        _selectedCodec = State(initialValue: session.codec)
        _selectedMaxWidth = State(initialValue: session.maxWidth)
        _selectedFPS = State(initialValue: session.fps)
        _selectedQuality = State(initialValue: session.quality)
    }

    var body: some View {
        ZStack {
            // Edge-to-edge full-screen ProMotion 120Hz hardware decoded desktop
            NativeDesktopSurface(
                transport: transport,
                singleFingerMode: singleFingerMode,
                naturalScroll: naturalScroll,
                scrollSensitivity: scrollSensitivity,
                onToggleDock: { withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { dockCollapsed.toggle() } },
                onToast: showToast,
                onZoomChanged: { zoomScale = $0 },
                resetZoomTrigger: resetZoomTrigger
            )
            .ignoresSafeArea()

            // Floating Dynamic-Island style Pro Control Dock
            VStack(spacing: 10) {
                if dockCollapsed {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                dockCollapsed = false
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image("BrandIcon")
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 22, height: 22)
                                Circle()
                                    .fill(transport.isConnected ? Color.green : Color.orange)
                                    .frame(width: 6, height: 6)
                                if transport.fps > 0 {
                                    Text("\(transport.fps) FPS")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.92))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(StreamUITheme.glassDark, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                            .shadow(color: .black.opacity(0.35), radius: 12, x: 0, y: 6)
                        }
                        .opacity(0.8)
                        .padding(.trailing, 14)
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            // Brand + Live FPS/RTT pill (tap to toggle floating Pro HUD)
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) { showTelemetryHUD.toggle() }
                            } label: {
                                HStack(spacing: 6) {
                                    Image("BrandIcon")
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 22, height: 22)

                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(transport.fps > 0 ? "\(transport.fps) FPS" : "连接中")
                                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(transport.fps >= 58 ? Color.green : Color.white)
                                        Text("\(session.routeLabel) · \(transport.rttMs > 0 ? "\(transport.rttMs)ms" : "--") · \(transport.activeTransportLabel)")
                                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                                            .foregroundStyle(session.routeLabel == "Tailscale" ? Color.cyan : Color.white.opacity(0.65))
                                    }
                                }
                                .padding(.leading, 6)
                                .padding(.trailing, 8)
                            }
                            .buttonStyle(.plain)

                            Divider()
                                .frame(height: 20)
                                .overlay(Color.white.opacity(0.14))

                            // 3-way Touch Mode: Direct Touch -> Trackpad -> 1-Finger Scroll
                            dockButton(
                                icon: singleFingerMode.icon,
                                title: singleFingerMode.label,
                                active: singleFingerMode != .drag
                            ) {
                                singleFingerMode = singleFingerMode.next
                                showToast(singleFingerMode.toastDesc)
                            }

                            // Live PC Webcam
                            dockButton(icon: "video.fill", title: "摄像头", active: showCamera) {
                                showCamera = true
                            }

                            // Live PC System Audio Toggle
                            dockButton(
                                icon: audioPlayer.isPlaying ? "speaker.wave.2.fill" : "speaker.slash.fill",
                                title: nil,
                                active: audioPlayer.isPlaying
                            ) {
                                audioPlayer.toggle(connection: session)
                                showToast(audioPlayer.isPlaying ? "已开启电脑实时音频" : "已静音电脑音频")
                            }

                            // Keyboard
                            dockButton(icon: "keyboard.fill", title: "键盘", active: showKeyboard) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    showKeyboard.toggle()
                                }
                            }

                            // Windows Shortcuts
                            dockButton(icon: "command", title: "快捷键", active: showShortcuts) {
                                showShortcuts = true
                            }

                            // System Controls (Lock/Unlock/Volume/Clipboard/Monitors)
                            dockButton(icon: "bolt.shield.fill", title: "系统", active: showSystemControls) {
                                showSystemControls = true
                            }

                            // Bidirectional File Manager
                            dockButton(icon: "folder.fill", title: "文件", active: showFileManager) {
                                showFileManager = true
                            }

                            // Stream Quality Settings
                            dockButton(icon: "slider.horizontal.3", title: nil, active: showSettings) {
                                showSettings = true
                            }

                            // Collapse
                            dockButton(icon: "chevron.up", title: nil, active: false) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                    dockCollapsed = true
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(StreamUITheme.glassDark, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                        .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                }

                // Optional Moonlight-style Pro Telemetry HUD Overlay
                if showTelemetryHUD {
                    HStack(spacing: 11) {
                        hudMetric("路线", session.routeLabel, color: session.routeLabel == "Tailscale" ? .cyan : .green)
                        hudMetric("FPS", "\(transport.fps)", color: transport.fps >= 58 ? .green : .orange)
                        hudMetric("RTT", "\(transport.rttMs)ms", color: .cyan)
                        hudMetric("协议", transport.activeTransportLabel, color: .green)
                        hudMetric("码率", String(format: "%.1fM", transport.bitrateMbps), color: .white)
                        hudMetric("FEC救回", "\(transport.fecRecoveredTotal)", color: .mint)
                        hudMetric("丢帧", "\(transport.droppedFramesTotal)", color: transport.droppedFramesTotal == 0 ? .white : .orange)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                    .allowsHitTesting(false)
                }

                if zoomScale > 1.05 {
                    HStack {
                        Spacer()
                        Button {
                            resetZoomTrigger += 1
                        } label: {
                            Label(String(format: "%.1fx · 复原视野", zoomScale), systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .background(StreamUITheme.glassDark, in: Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                        }
                        .padding(.trailing, 14)
                    }
                }

                Spacer()

                if showKeyboard {
                    NativeKeyboardBar(transport: transport, onClose: {
                        withAnimation(.easeInOut(duration: 0.2)) { showKeyboard = false }
                    })
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.top, 10)

            // Zero-Mystery-Black-Screen First-Frame Progress Overlay (vanishes in <0.4s when frame #1 renders!)
            if !transport.hasFirstFrame {
                VStack(spacing: 18) {
                    Image("BrandIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 68, height: 68)
                        .shadow(color: StreamUITheme.brandEnd.opacity(0.5), radius: 18)

                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white)
                            Text(transport.connectionStage)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        Text("路线：\(session.routeLabel) (\(session.host)) · \(selectedMaxWidth == 0 ? "原生 2.8K" : "\(selectedMaxWidth)p") @ \(selectedFPS)Hz")
                            .font(.caption.monospaced())
                            .foregroundStyle(Color.white.opacity(0.62))
                    }

                    Button("取消并返回") {
                        audioPlayer.stop()
                        transport.stop()
                        onDisconnect()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.10), in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(28)
                .background(StreamUITheme.glassDark, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
                .transition(.opacity)
            }

            // Frosted Toast
            if let toast = toastText {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(StreamUITheme.glassDark, in: Capsule())
                        .overlay(Capsule().stroke(StreamUITheme.brandStart.opacity(0.45), lineWidth: 1))
                        .shadow(color: .black.opacity(0.4), radius: 14, x: 0, y: 6)
                        .padding(.bottom, showKeyboard ? 168 : 28)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            transport.onNeedsFailover = {
                onRequestFailover()
            }
            transport.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            audioPlayer.stop()
            transport.stop()
        }
        .sheet(isPresented: $showCamera) {
            CameraSheet(connection: session, onToast: showToast)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSystemControls) {
            SystemControlSheet(connection: session, transport: transport, onToast: showToast)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showFileManager) {
            FileManagerSheet(connection: session, onToast: showToast)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showShortcuts) {
            ShortcutsSheet(transport: transport, onToast: showToast)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSettings) {
            StreamSettingsSheet(
                transport: transport,
                codec: $selectedCodec,
                maxWidth: $selectedMaxWidth,
                fps: $selectedFPS,
                quality: $selectedQuality,
                transportPref: $transportPref,
                fecPercent: $fecPercent,
                bitrateMbps: $bitrateMbps,
                naturalScroll: $naturalScroll,
                scrollSensitivity: $scrollSensitivity,
                showTelemetryHUD: $showTelemetryHUD,
                onApply: {
                    transport.updateStreamConfig(
                        codec: selectedCodec,
                        maxWidth: selectedMaxWidth,
                        fps: selectedFPS,
                        quality: selectedQuality
                    )
                    transport.updateAdvancedOptions(
                        transport: transportPref,
                        fecPercent: fecPercent,
                        bitrateMbps: bitrateMbps
                    )
                    showToast("已应用画质、码率与 UDP+FEC 传输参数")
                },
                onDisconnect: {
                    showSettings = false
                    audioPlayer.stop()
                    transport.stop()
                    onDisconnect()
                }
            )
            .preferredColorScheme(.dark)
        }
    }

    private func hudMetric(_ label: String, _ value: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.5))
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
        }
    }

    private func dockButton(icon: String, title: String?, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                if let title {
                    Text(title).font(.system(size: 12, weight: .semibold))
                }
            }
            .padding(.horizontal, title == nil ? 10 : 11)
            .padding(.vertical, 8)
            .background(
                active
                    ? AnyShapeStyle(StreamUITheme.brandGradient)
                    : AnyShapeStyle(Color.white.opacity(0.06)),
                in: Capsule()
            )
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func showToast(_ msg: String) {
        withAnimation(.easeInOut(duration: 0.16)) {
            toastText = msg
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastText == msg {
                withAnimation(.easeInOut(duration: 0.2)) { toastText = nil }
            }
        }
    }
}

// MARK: - Refined Floating Chinese/English Keyboard Bar

private struct NativeKeyboardBar: View {
    let transport: UDPTransport
    let onClose: () -> Void

    @State private var text = ""
    @State private var latchedMods: Set<UInt16> = []
    @FocusState private var isFocused: Bool

    private let quickKeys: [(String, UInt16)] = [
        ("⊞ Win", WinVK.lWin),
        ("Esc", WinVK.escape),
        ("Tab", WinVK.tab),
        ("⌫", WinVK.backspace),
        ("Del", WinVK.delete),
        ("↵ Enter", WinVK.enter),
        ("←", WinVK.left),
        ("↑", WinVK.up),
        ("↓", WinVK.down),
        ("→", WinVK.right),
        ("Home", WinVK.home),
        ("End", WinVK.end),
    ]

    private let modKeys: [(String, UInt16)] = [
        ("Ctrl", WinVK.ctrl),
        ("Alt", WinVK.alt),
        ("Shift", WinVK.shift),
        ("Win", WinVK.lWin),
    ]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                TextField("输入中文 / 英文，按发送直接键入电脑...", text: $text)
                    .focused($isFocused)
                    .submitLabel(.send)
                    .onSubmit { sendText() }
                    .onChange(of: text) { newVal in
                        if !latchedMods.isEmpty, newVal.count == 1, let ch = newVal.first, let vk = WinVK.fromASCII(ch) {
                            transport.sendHotkey(Array(latchedMods) + [vk])
                            latchedMods.removeAll()
                            text = ""
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.white)

                Button {
                    sendText()
                } label: {
                    Text("发送")
                        .font(.subheadline.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(StreamUITheme.brandGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(.white)
                }

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(modKeys, id: \.0) { label, vk in
                        let active = latchedMods.contains(vk)
                        Button(label) {
                            if active { latchedMods.remove(vk) } else { latchedMods.insert(vk) }
                        }
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            active ? AnyShapeStyle(StreamUITheme.brandGradient) : AnyShapeStyle(Color.white.opacity(0.11)),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    }

                    Divider()
                        .frame(height: 18)
                        .overlay(Color.white.opacity(0.18))
                        .padding(.horizontal, 2)

                    ForEach(quickKeys, id: \.0) { label, vk in
                        Button(label) { fireKey(vk) }
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        .padding(14)
        .background(StreamUITheme.glassDark, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.white.opacity(0.15), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 22, x: 0, y: 10)
        .frame(maxWidth: 760)
        .onAppear { isFocused = true }
    }

    private func fireKey(_ vk: UInt16) {
        if latchedMods.isEmpty {
            transport.sendKey(vk: vk, action: .tap)
        } else {
            transport.sendHotkey(Array(latchedMods) + [vk])
            latchedMods.removeAll()
        }
    }

    private func sendText() {
        if text.isEmpty {
            fireKey(WinVK.enter)
            return
        }
        transport.sendUnicodeText(text)
        text = ""
    }
}

// MARK: - Modern Shortcuts Sheet

private struct ShortcutsSheet: View {
    let transport: UDPTransport
    let onToast: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private let items: [(String, String, String, [UInt16])] = [
        ("开始菜单", "Win", "square.grid.2x2.fill", [WinVK.lWin]),
        ("显示桌面", "Win + D", "macwindow.on.rectangle", [WinVK.lWin, 0x44]),
        ("切换窗口", "Alt + Tab", "rectangle.on.rectangle", [WinVK.alt, WinVK.tab]),
        ("任务视图", "Win + Tab", "square.stack.3d.up.fill", [WinVK.lWin, WinVK.tab]),
        ("文件管理器", "Win + E", "folder.fill", [WinVK.lWin, 0x45]),
        ("任务管理器", "Ctrl+Shift+Esc", "gauge.with.dots.needle.67percent", [WinVK.ctrl, WinVK.shift, WinVK.escape]),
        ("关闭窗口", "Alt + F4", "xmark.square.fill", [WinVK.alt, WinVK.f4]),
        ("复制", "Ctrl + C", "doc.on.doc.fill", [WinVK.ctrl, 0x43]),
        ("粘贴", "Ctrl + V", "doc.on.clipboard.fill", [WinVK.ctrl, 0x56]),
        ("撤销", "Ctrl + Z", "arrow.uturn.backward", [WinVK.ctrl, 0x5A]),
        ("全选", "Ctrl + A", "selection.pin.in.out", [WinVK.ctrl, 0x41]),
        ("保存", "Ctrl + S", "tray.and.arrow.down.fill", [WinVK.ctrl, 0x53]),
        ("区域截图", "Win+Shift+S", "camera.viewfinder", [WinVK.lWin, WinVK.shift, 0x53]),
        ("刷新页面", "F5", "arrow.clockwise", [WinVK.f5]),
        ("锁定电脑", "Win + L", "lock.fill", [WinVK.lWin, 0x4C]),
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                StreamUITheme.sheetBg.ignoresSafeArea()
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 12)], spacing: 12) {
                        ForEach(items, id: \.0) { name, keysLabel, icon, vks in
                            Button {
                                if vks.count == 1 {
                                    transport.sendKey(vk: vks[0], action: .tap)
                                } else {
                                    transport.sendHotkey(vks)
                                }
                                onToast("已发送 \(name)")
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 10) {
                                    Image(systemName: icon)
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(StreamUITheme.brandStart)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(name)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.white)
                                        Text(keysLabel)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(Color.white.opacity(0.55))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .background(StreamUITheme.cardDark, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("Windows 快捷指令")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }
}

// MARK: - Modern Stream Settings & Telemetry Sheet

private struct StreamSettingsSheet: View {
    @ObservedObject var transport: UDPTransport
    @Binding var codec: VideoCodecChoice
    @Binding var maxWidth: Int
    @Binding var fps: Int
    @Binding var quality: Int
    @Binding var transportPref: TransportPreference
    @Binding var fecPercent: Int
    @Binding var bitrateMbps: Int
    @Binding var naturalScroll: Bool
    @Binding var scrollSensitivity: CGFloat
    @Binding var showTelemetryHUD: Bool
    let onApply: () -> Void
    let onDisconnect: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                StreamUITheme.sheetBg.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        // Telemetry grid
                        HStack(spacing: 10) {
                            telemetryTile(label: "实时帧率", value: "\(transport.fps) FPS", accent: transport.fps >= 58 ? .green : .orange)
                            telemetryTile(label: "传输通道", value: "\(transport.activeTransportLabel) · \(transport.rttMs)ms", accent: StreamUITheme.brandStart)
                            telemetryTile(label: "FEC纠错 / 码率", value: "\(transport.fecRecoveredTotal)包 · \(String(format: "%.1fM", transport.bitrateMbps))", accent: .cyan)
                        }

                        // Moonlight/Sunshine Low-Latency Network Engine card
                        VStack(alignment: .leading, spacing: 14) {
                            Text("电竞低延迟传输引擎 (Moonlight / Sunshine 模式)")
                                .font(.headline)
                                .foregroundStyle(.white)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("传输协议").font(.caption).foregroundStyle(.secondary)
                                Picker("传输协议", selection: $transportPref) {
                                    ForEach(TransportPreference.allCases) { p in
                                        Text(p.label).tag(p)
                                    }
                                }
                                .pickerStyle(.segmented)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Reed-Solomon FEC 前向纠错冗余").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(fecPercent)%").font(.caption.bold().monospacedDigit()).foregroundStyle(StreamUITheme.brandStart)
                                }
                                Picker("FEC", selection: $fecPercent) {
                                    Text("15% 省流").tag(15)
                                    Text("22% 均衡").tag(22)
                                    Text("30% 强抗丢包").tag(30)
                                }
                                .pickerStyle(.segmented)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("目标视频码率（0 = 自动 ABR 动态调节）").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(bitrateMbps == 0 ? "自动 ABR" : "\(bitrateMbps) Mbps")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(StreamUITheme.brandStart)
                                }
                                Slider(
                                    value: Binding(
                                        get: { Double(bitrateMbps) },
                                        set: { bitrateMbps = Int($0) }
                                    ),
                                    in: 0...50,
                                    step: 2
                                )
                                .tint(StreamUITheme.brandStart)
                            }
                        }
                        .padding(18)
                        .background(StreamUITheme.cardDark, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))

                        // Stream quality card
                        VStack(alignment: .leading, spacing: 14) {
                            Text("画面与解码参数")
                                .font(.headline)
                                .foregroundStyle(.white)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("硬件编码格式").font(.caption).foregroundStyle(.secondary)
                                Picker("编码格式", selection: $codec) {
                                    ForEach(VideoCodecChoice.allCases) { c in Text(c.label).tag(c) }
                                }
                                .pickerStyle(.segmented)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text("分辨率").font(.caption).foregroundStyle(.secondary)
                                Picker("分辨率", selection: $maxWidth) {
                                    Text("原生 2.8K").tag(0)
                                    Text("2240").tag(2240)
                                    Text("1920").tag(1920)
                                    Text("1440").tag(1440)
                                }
                                .pickerStyle(.segmented)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text("目标帧率").font(.caption).foregroundStyle(.secondary)
                                Picker("目标帧率", selection: $fps) {
                                    Text("60 FPS").tag(60)
                                    Text("90 FPS").tag(90)
                                    Text("120 FPS").tag(120)
                                }
                                .pickerStyle(.segmented)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("画面清晰度").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(quality)%").font(.caption.bold().monospacedDigit()).foregroundStyle(StreamUITheme.brandStart)
                                }
                                Slider(
                                    value: Binding(
                                        get: { Double(quality) },
                                        set: { quality = Int($0) }
                                    ),
                                    in: 55...95,
                                    step: 1
                                )
                                .tint(StreamUITheme.brandStart)
                            }

                            Button {
                                onApply()
                                dismiss()
                            } label: {
                                Text("应用画质与帧率参数")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(StreamUITheme.brandGradient, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(18)
                        .background(StreamUITheme.cardDark, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))

                        // Touch & HUD preferences card
                        VStack(alignment: .leading, spacing: 14) {
                            Text("触控与性能监视器")
                                .font(.headline)
                                .foregroundStyle(.white)

                            Toggle("常显悬浮性能监视器 (FPS / 延迟 / 码率)", isOn: $showTelemetryHUD)
                                .tint(StreamUITheme.brandStart)

                            Toggle("自然滚动方向（手指上推向上滚动）", isOn: $naturalScroll)
                                .tint(StreamUITheme.brandStart)

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("滚动灵敏度").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(String(format: "%.1fx", scrollSensitivity)).font(.caption.bold().monospacedDigit())
                                }
                                Slider(value: $scrollSensitivity, in: 0.6...3.0, step: 0.1)
                                    .tint(StreamUITheme.brandStart)
                            }
                        }
                        .padding(18)
                        .background(StreamUITheme.cardDark, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))

                        // Actions card
                        HStack(spacing: 12) {
                            Button {
                                transport.requestKeyframeThrottled(force: true)
                                dismiss()
                            } label: {
                                Label("刷新关键帧", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .foregroundStyle(.white)
                            }

                            Button {
                                onDisconnect()
                            } label: {
                                Label("断开连接", systemImage: "power")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(Color.red.opacity(0.18), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.red.opacity(0.35), lineWidth: 1))
                                    .foregroundStyle(Color(red: 1.0, green: 0.52, blue: 0.52))
                            }
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("画质与控制设置")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }

    private func telemetryTile(label: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.55))
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(StreamUITheme.cardDark, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }
}
