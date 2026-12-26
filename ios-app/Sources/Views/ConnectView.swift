import SwiftUI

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

    private var codec: VideoCodecChoice {
        get { VideoCodecChoice(rawValue: codecRaw) ?? .hevc }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.04, green: 0.07, blue: 0.14), Color(red: 0.02, green: 0.03, blue: 0.06)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 8) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 46, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
                            )
                        Text("RemoteC Native")
                            .font(.system(size: 30, weight: .bold))
                        Text("原生 UDP · 120Hz ProMotion 硬件直出")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 28)

                    VStack(spacing: 14) {
                        HStack(spacing: 10) {
                            TextField("电脑 IP（如 10.110.163.80 或 Tailscale IP）", text: $host)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .padding(14)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

                            TextField("端口", text: $portText)
                                .keyboardType(.numberPad)
                                .frame(width: 82)
                                .padding(14)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        }

                        SecureField("访问 PIN / 密码", text: $pin)
                            .padding(14)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

                        Toggle("使用 HTTPS 加密鉴权（默认开启）", isOn: $useHTTPS)
                            .padding(.horizontal, 4)

                        Divider().overlay(Color.white.opacity(0.1))

                        VStack(alignment: .leading, spacing: 10) {
                            Text("编码格式").font(.caption).foregroundStyle(.secondary)
                            Picker("编码", selection: $codecRaw) {
                                ForEach(VideoCodecChoice.allCases) { item in
                                    Text(item.label).tag(item.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)

                            Text("画面分辨率").font(.caption).foregroundStyle(.secondary)
                            Picker("分辨率", selection: $maxWidth) {
                                Text("原生 2.8K").tag(0)
                                Text("2240").tag(2240)
                                Text("1920").tag(1920)
                                Text("1440").tag(1440)
                            }
                            .pickerStyle(.segmented)

                            Text("目标帧率").font(.caption).foregroundStyle(.secondary)
                            Picker("帧率", selection: $fps) {
                                Text("60 FPS").tag(60)
                                Text("90 FPS").tag(90)
                                Text("120 FPS").tag(120)
                            }
                            .pickerStyle(.segmented)
                        }

                        if let err = appState.errorMessage {
                            Text(err)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                        }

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
                            HStack {
                                if appState.isConnecting {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "bolt.fill")
                                }
                                Text(appState.isConnecting ? "正在建立 UDP 极速通道..." : "连接电脑")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(
                                LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing),
                                in: RoundedRectangle(cornerRadius: 14)
                            )
                            .foregroundStyle(.white)
                        }
                        .disabled(appState.isConnecting || host.isEmpty || pin.isEmpty)
                    }
                    .padding(22)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
                    .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.white.opacity(0.12), lineWidth: 1))
                    .frame(maxWidth: 480)
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
        }
    }
}
