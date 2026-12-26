import SwiftUI
import UIKit

/// Pro Windows System Control Center: Volume, Media, Lock/Unlock/Wake/Power, Keep-Awake,
/// Bidirectional Clipboard Sync, and Multi-Monitor Switcher.
struct SystemControlSheet: View {
    let connection: ActiveConnection
    let transport: UDPTransport
    let onToast: (String) -> Void

    @State private var volume: Double = 50
    @State private var muted = false
    @State private var keepAwake = false
    @State private var privilege: PowerPrivilegeInfo?
    @State private var monitors: [MonitorItem] = []
    @State private var activeMonitor: Int = 1
    @State private var windowsPin = ""
    @State private var clipboardDraft = ""
    @State private var confirmPowerAction: (String, String)?
    @State private var statusBanner: String?

    @Environment(\.dismiss) private var dismiss

    private var api: RemoteAPIClient { RemoteAPIClient(connection: connection) }
    private let cardBg = Color(red: 0.075, green: 0.108, blue: 0.195)
    private let sheetBg = Color(red: 0.032, green: 0.048, blue: 0.095)
    private let brandBlue = Color(red: 0.024, green: 0.529, blue: 0.996)

    var body: some View {
        NavigationStack {
            ZStack {
                sheetBg.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        if let banner = statusBanner {
                            Text(banner)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(brandBlue.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(brandBlue.opacity(0.4), lineWidth: 1))
                        }

                        // 1. Volume & Media Control
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Label("电脑音量与媒体控制", systemImage: "speaker.wave.2.fill")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                Spacer()
                                Text(muted ? "已静音" : "\(Int(volume))%")
                                    .font(.subheadline.bold().monospacedDigit())
                                    .foregroundStyle(brandBlue)
                            }

                            HStack(spacing: 12) {
                                Button {
                                    muted.toggle()
                                    Task { try? await api.setVolume(muted: muted) }
                                } label: {
                                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                        .frame(width: 40, height: 40)
                                        .background(muted ? Color.red.opacity(0.22) : Color.white.opacity(0.09), in: Circle())
                                        .foregroundStyle(muted ? .red : .white)
                                }

                                Slider(value: $volume, in: 0...100, step: 2) { editing in
                                    if !editing {
                                        Task { try? await api.setVolume(level: Int(volume), muted: false) }
                                    }
                                }
                                .tint(brandBlue)
                            }

                            HStack(spacing: 10) {
                                mediaBtn(icon: "backward.fill", label: "上一曲", action: "prev")
                                mediaBtn(icon: "playpause.fill", label: "播放/暂停", action: "play_pause")
                                mediaBtn(icon: "forward.fill", label: "下一曲", action: "next")
                            }
                        }
                        .padding(18)
                        .background(cardBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))

                        // 2. Bidirectional Clipboard Sync
                        VStack(alignment: .leading, spacing: 12) {
                            Label("iPad ⇄ 电脑剪贴板同步", systemImage: "doc.on.clipboard.fill")
                                .font(.headline)
                                .foregroundStyle(.white)

                            HStack(spacing: 10) {
                                Button {
                                    let clip = UIPasteboard.general.string ?? clipboardDraft
                                    guard !clip.isEmpty else {
                                        statusBanner = "iPad 剪贴板为空"
                                        return
                                    }
                                    Task {
                                        try? await api.pushClipboard(clip, autoPaste: true)
                                        await MainActor.run {
                                            statusBanner = "✓ 已发送并自动粘贴到电脑"
                                            onToast("已发送剪贴板并粘贴")
                                        }
                                    }
                                } label: {
                                    Label("发到电脑并粘贴", systemImage: "arrow.up.doc.fill")
                                        .font(.caption.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                        .background(brandBlue, in: RoundedRectangle(cornerRadius: 12))
                                        .foregroundStyle(.white)
                                }

                                Button {
                                    Task {
                                        if let txt = try? await api.pullClipboard() {
                                            await MainActor.run {
                                                UIPasteboard.general.string = txt
                                                clipboardDraft = txt
                                                statusBanner = txt.isEmpty ? "电脑剪贴板为空" : "✓ 已同步电脑剪贴板到 iPad（\(txt.count) 字符）"
                                                onToast("已获取电脑剪贴板")
                                            }
                                        }
                                    }
                                } label: {
                                    Label("拉取电脑剪贴板", systemImage: "arrow.down.doc.fill")
                                        .font(.caption.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                        .padding(18)
                        .background(cardBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))

                        // 3. Multi-Monitor Switcher
                        if monitors.count > 1 {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("切换电脑显示器", systemImage: "display.2")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(monitors) { mon in
                                            let active = mon.index == activeMonitor
                                            Button {
                                                activeMonitor = mon.index
                                                transport.switchMonitor(UInt8(mon.index))
                                                onToast("已切换至 \(mon.name)")
                                            } label: {
                                                Text(mon.name)
                                                    .font(.caption.bold())
                                                    .padding(.horizontal, 14)
                                                    .padding(.vertical, 10)
                                                    .background(active ? brandBlue : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(18)
                            .background(cardBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
                        }

                        // 4. Lock / Remote Unlock / Power Controls
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Label("系统电源、锁屏与远程解锁", systemImage: "power.circle.fill")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                Spacer()
                                if privilege?.is_system == true {
                                    Text("SYSTEM 权限就绪")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.green.opacity(0.2), in: Capsule())
                                        .foregroundStyle(.green)
                                }
                            }

                            Toggle("开启防休眠常驻（息屏后保持在线不断连）", isOn: $keepAwake)
                                .tint(brandBlue)
                                .onChange(of: keepAwake) { val in
                                    Task {
                                        if let msg = try? await api.setKeepAwake(val) {
                                            await MainActor.run { statusBanner = msg }
                                        }
                                    }
                                }

                            // Remote Windows Lock-Screen Unlock
                            HStack(spacing: 8) {
                                SecureField("输入 Windows 开机 PIN 远程解锁...", text: $windowsPin)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                                    .foregroundStyle(.white)

                                Button("远程解锁") {
                                    guard !windowsPin.isEmpty else { return }
                                    let p = windowsPin
                                    Task {
                                        do {
                                            let msg = try await api.unlockPC(windowsPin: p)
                                            await MainActor.run {
                                                windowsPin = ""
                                                statusBanner = "✓ \(msg)"
                                                onToast(msg)
                                            }
                                        } catch {
                                            await MainActor.run { statusBanner = error.localizedDescription }
                                        }
                                    }
                                }
                                .font(.caption.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .background(Color.green.opacity(0.8), in: RoundedRectangle(cornerRadius: 11))
                                .foregroundStyle(.white)
                            }

                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                                powerTile(icon: "lock.fill", title: "锁屏", color: .blue) {
                                    runPower("lock")
                                }
                                powerTile(icon: "moon.zzz.fill", title: "关闭屏幕", color: .indigo) {
                                    runPower("display_off")
                                }
                                powerTile(icon: "sun.max.fill", title: "唤醒屏幕", color: .teal) {
                                    Task {
                                        if let msg = try? await api.wakeScreen() {
                                            await MainActor.run {
                                                statusBanner = msg
                                                onToast(msg)
                                            }
                                        }
                                    }
                                }
                                powerTile(icon: "bed.double.fill", title: "睡眠", color: .orange) {
                                    confirmPowerAction = ("sleep", "确定让电脑进入睡眠状态吗？")
                                }
                                powerTile(icon: "arrow.clockwise.circle.fill", title: "重启电脑", color: .orange) {
                                    confirmPowerAction = ("restart", "确定立即重启 Windows 电脑吗？")
                                }
                                powerTile(icon: "power", title: "关机", color: .red) {
                                    confirmPowerAction = ("shutdown", "确定立即关闭 Windows 电脑吗？")
                                }
                            }
                        }
                        .padding(18)
                        .background(cardBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
                    }
                    .padding(18)
                }
            }
            .navigationTitle("系统与电源控制")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
            .onAppear { loadInitial() }
            .alert(
                "确认系统电源操作",
                isPresented: Binding(
                    get: { confirmPowerAction != nil },
                    set: { if !$0 { confirmPowerAction = nil } }
                )
            ) {
                Button("取消", role: .cancel) { confirmPowerAction = nil }
                Button("确认执行", role: .destructive) {
                    if let act = confirmPowerAction?.0 {
                        runPower(act)
                    }
                    confirmPowerAction = nil
                }
            } message: {
                Text(confirmPowerAction?.1 ?? "")
            }
        }
    }

    private func mediaBtn(icon: String, label: String, action: String) -> some View {
        Button {
            Task {
                try? await api.sendMedia(action)
                await MainActor.run { onToast("媒体指令：\(label)") }
            }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                Text(label).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(.white)
        }
    }

    private func powerTile(icon: String, title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func runPower(_ action: String) {
        Task {
            do {
                let msg = try await api.sendPower(action)
                await MainActor.run {
                    statusBanner = "✓ \(msg)"
                    onToast(msg)
                }
            } catch {
                await MainActor.run { statusBanner = error.localizedDescription }
            }
        }
    }

    private func loadInitial() {
        Task {
            if let st = try? await api.fetchSystemStatus() {
                await MainActor.run {
                    if let v = st.volume { volume = Double(v) }
                    if let m = st.muted { muted = m }
                }
            }
            if let info = try? await api.fetchPowerInfo() {
                await MainActor.run {
                    privilege = info.privilege
                    keepAwake = info.privilege?.keep_awake ?? false
                }
            }
            if let mons = try? await api.listMonitors() {
                await MainActor.run { monitors = mons }
            }
        }
    }
}
