import SwiftUI

struct StreamView: View {
    let session: ActiveConnection
    let onDisconnect: () -> Void

    @StateObject private var transport: UDPTransport

    @State private var dockCollapsed = false
    @State private var singleFingerMode: SingleFingerMode = .drag
    @State private var showKeyboard = false
    @State private var showShortcuts = false
    @State private var showSettings = false

    @State private var zoomScale: CGFloat = 1.0
    @State private var resetZoomTrigger = 0
    @State private var naturalScroll = true
    @State private var scrollSensitivity: CGFloat = 1.6

    @State private var selectedCodec: VideoCodecChoice
    @State private var selectedMaxWidth: Int
    @State private var selectedFPS: Int
    @State private var selectedQuality: Int

    @State private var toastText: String?

    init(session: ActiveConnection, onDisconnect: @escaping () -> Void) {
        self.session = session
        self.onDisconnect = onDisconnect
        _transport = StateObject(wrappedValue: UDPTransport(session: session))
        _selectedCodec = State(initialValue: session.codec)
        _selectedMaxWidth = State(initialValue: session.maxWidth)
        _selectedFPS = State(initialValue: session.fps)
        _selectedQuality = State(initialValue: session.quality)
    }

    var body: some View {
        ZStack {
            NativeDesktopSurface(
                transport: transport,
                singleFingerMode: singleFingerMode,
                naturalScroll: naturalScroll,
                scrollSensitivity: scrollSensitivity,
                onToggleDock: { withAnimation(.easeInOut(duration: 0.18)) { dockCollapsed.toggle() } },
                onToast: showToast,
                onZoomChanged: { zoomScale = $0 },
                resetZoomTrigger: resetZoomTrigger
            )
            .ignoresSafeArea()

            // Floating top toolbar
            VStack {
                if dockCollapsed {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) { dockCollapsed = false }
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 40, height: 40)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 1))
                        }
                        .padding(.trailing, 12)
                    }
                } else {
                    HStack(spacing: 6) {
                        dockButton(
                            icon: singleFingerMode == .scroll ? "arrow.up.arrow.down" : "hand.point.up.left",
                            title: singleFingerMode == .scroll ? "单指滚屏" : "单指拖拽",
                            active: singleFingerMode == .scroll
                        ) {
                            singleFingerMode = singleFingerMode == .drag ? .scroll : .drag
                            showToast(singleFingerMode == .scroll ? "已切换为单指滚屏" : "已切换为单指拖拽")
                        }

                        dockButton(icon: "keyboard", title: "键盘", active: showKeyboard) {
                            showKeyboard.toggle()
                        }

                        dockButton(icon: "sparkles", title: "快捷键", active: showShortcuts) {
                            showShortcuts = true
                        }

                        dockButton(icon: "slider.horizontal.3", title: nil, active: showSettings) {
                            showSettings = true
                        }

                        dockButton(icon: "chevron.up", title: nil, active: false) {
                            withAnimation(.easeInOut(duration: 0.18)) { dockCollapsed = true }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                }

                if zoomScale > 1.05 {
                    HStack {
                        Spacer()
                        Button {
                            resetZoomTrigger += 1
                        } label: {
                            Label(String(format: "%.1fx · 复原", zoomScale), systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .padding(.trailing, 14)
                    }
                }

                Spacer()

                if showKeyboard {
                    NativeKeyboardBar(transport: transport, onClose: { showKeyboard = false })
                        .transition(.move(edge: .bottom))
                }
            }
            .padding(.top, 8)

            if let toast = toastText {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.15), lineWidth: 1))
                        .padding(.bottom, showKeyboard ? 140 : 28)
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            transport.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            transport.stop()
        }
        .sheet(isPresented: $showShortcuts) {
            ShortcutsSheet(transport: transport, onToast: showToast)
        }
        .sheet(isPresented: $showSettings) {
            StreamSettingsSheet(
                transport: transport,
                codec: $selectedCodec,
                maxWidth: $selectedMaxWidth,
                fps: $selectedFPS,
                quality: $selectedQuality,
                naturalScroll: $naturalScroll,
                scrollSensitivity: $scrollSensitivity,
                onApply: {
                    transport.updateStreamConfig(
                        codec: selectedCodec,
                        maxWidth: selectedMaxWidth,
                        fps: selectedFPS,
                        quality: selectedQuality
                    )
                    showToast("已应用画质与帧率设置")
                },
                onDisconnect: {
                    showSettings = false
                    transport.stop()
                    onDisconnect()
                }
            )
        }
    }

    private func dockButton(icon: String, title: String?, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                if let title {
                    Text(title).font(.system(size: 13, weight: .medium))
                }
            }
            .padding(.horizontal, title == nil ? 10 : 12)
            .padding(.vertical, 8)
            .background(active ? Color.blue : Color.clear, in: Capsule())
            .foregroundStyle(.white)
        }
    }

    private func showToast(_ msg: String) {
        toastText = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if toastText == msg { toastText = nil }
        }
    }
}

// MARK: - Native Chinese/English Keyboard & Modifier Bar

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
        ("Enter", WinVK.enter),
        ("←", WinVK.left),
        ("↑", WinVK.up),
        ("↓", WinVK.down),
        ("→", WinVK.right),
        ("Home", WinVK.home),
        ("End", WinVK.end),
    ]

    private let modKeys: [(String, UInt16)] = [
        ("Ctrl+", WinVK.ctrl),
        ("Alt+", WinVK.alt),
        ("Shift+", WinVK.shift),
        ("Win+", WinVK.lWin),
    ]

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("输入中文/英文，按发送或回车键入电脑...", text: $text)
                    .focused($isFocused)
                    .submitLabel(.send)
                    .onSubmit { sendText() }
                    .onChange(of: text) { newVal in
                        // If modifier is latched and single ASCII char entered, fire combo immediately!
                        if !latchedMods.isEmpty, newVal.count == 1, let ch = newVal.first, let vk = WinVK.fromASCII(ch) {
                            transport.sendHotkey(Array(latchedMods) + [vk])
                            latchedMods.removeAll()
                            text = ""
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))

                Button("发送") { sendText() }
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.blue, in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.1), in: Circle())
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickKeys, id: \.0) { label, vk in
                        Button(label) { fireKey(vk) }
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                    }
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
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(active ? Color.blue : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                    }
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial)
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

// MARK: - Shortcuts Sheet

private struct ShortcutsSheet: View {
    let transport: UDPTransport
    let onToast: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private let items: [(String, String, [UInt16])] = [
        ("开始菜单", "Win", [WinVK.lWin]),
        ("显示桌面", "Win + D", [WinVK.lWin, 0x44]),
        ("切换窗口", "Alt + Tab", [WinVK.alt, WinVK.tab]),
        ("任务视图", "Win + Tab", [WinVK.lWin, WinVK.tab]),
        ("资源管理器", "Win + E", [WinVK.lWin, 0x45]),
        ("任务管理器", "Ctrl+Shift+Esc", [WinVK.ctrl, WinVK.shift, WinVK.escape]),
        ("关闭窗口", "Alt + F4", [WinVK.alt, WinVK.f4]),
        ("复制", "Ctrl + C", [WinVK.ctrl, 0x43]),
        ("粘贴", "Ctrl + V", [WinVK.ctrl, 0x56]),
        ("撤销", "Ctrl + Z", [WinVK.ctrl, 0x5A]),
        ("全选", "Ctrl + A", [WinVK.ctrl, 0x41]),
        ("保存", "Ctrl + S", [WinVK.ctrl, 0x53]),
        ("区域截图", "Win+Shift+S", [WinVK.lWin, WinVK.shift, 0x53]),
        ("刷新", "F5", [WinVK.f5]),
        ("锁定电脑", "Win + L", [WinVK.lWin, 0x4C]),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                    ForEach(items, id: \.0) { name, keysLabel, vks in
                        Button {
                            if vks.count == 1 {
                                transport.sendKey(vk: vks[0], action: .tap)
                            } else {
                                transport.sendHotkey(vks)
                            }
                            onToast("已发送 \(name)")
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(name).font(.subheadline.bold()).foregroundStyle(.white)
                                Text(keysLabel).font(.caption2).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Windows 快捷键")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }
}

// MARK: - Stream Settings & Live Telemetry Sheet

private struct StreamSettingsSheet: View {
    @ObservedObject var transport: UDPTransport
    @Binding var codec: VideoCodecChoice
    @Binding var maxWidth: Int
    @Binding var fps: Int
    @Binding var quality: Int
    @Binding var naturalScroll: Bool
    @Binding var scrollSensitivity: CGFloat
    let onApply: () -> Void
    let onDisconnect: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("实时硬件推流状态") {
                    HStack {
                        Text("硬件解码")
                        Spacer()
                        Text("\(transport.activeCodecLabel) · VideoToolbox").foregroundStyle(.green)
                    }
                    HStack {
                        Text("实时分辨率")
                        Spacer()
                        Text("\(transport.videoWidth)×\(transport.videoHeight)")
                    }
                    HStack {
                        Text("实时帧率 / UDP 延迟")
                        Spacer()
                        Text("\(transport.fps) FPS · \(transport.rttMs) ms")
                    }
                }

                Section("画面与性能") {
                    Picker("编码格式", selection: $codec) {
                        ForEach(VideoCodecChoice.allCases) { c in Text(c.label).tag(c) }
                    }
                    Picker("分辨率", selection: $maxWidth) {
                        Text("原生 2.8K (点对点)").tag(0)
                        Text("超清 2240").tag(2240)
                        Text("流畅 1920").tag(1920)
                        Text("省流 1440").tag(1440)
                    }
                    Picker("目标帧率", selection: $fps) {
                        Text("60 FPS").tag(60)
                        Text("90 FPS").tag(90)
                        Text("120 FPS").tag(120)
                    }
                    Stepper("画质清晰度：\(quality)%", value: $quality, in: 55...95, step: 3)

                    Button("应用流媒体参数") {
                        onApply()
                    }
                }

                Section("手势偏好") {
                    Toggle("自然滚动方向", isOn: $naturalScroll)
                    HStack {
                        Text("滚动灵敏度")
                        Slider(value: $scrollSensitivity, in: 0.6...3.0, step: 0.1)
                        Text(String(format: "%.1fx", scrollSensitivity)).monospacedDigit()
                    }
                }

                Section {
                    Button("手动刷新关键帧 (IDR)") {
                        transport.requestKeyframeThrottled(force: true)
                    }
                    Button("断开连接", role: .destructive) {
                        onDisconnect()
                    }
                }
            }
            .navigationTitle("原生端设置")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }
}
