# RemoteC — Windows 11 桌面客户端 + iPad 原生 120Hz 远程控制

RemoteC 包含 **Windows 独立桌面客户端 (`RemoteC.exe`)** 与 **iPadOS 原生 SwiftUI 客户端 (`.ipa`)**（并保留 Web/PWA 备用访问），专为 **Windows 11 家庭版** 打造原生 **2.8K (`2880×1800`) · 120FPS 硬件推流**体验。

## 核心亮点

- **原生 UDP 120FPS 极速协议（端口 `8766`）**：彻底摆脱浏览器 TCP 队头阻塞与 60Hz 限流，直接通过 Apple `Network.framework` + `AVSampleBufferDisplayLayer` / `VideoToolbox` 硬件直出 **HEVC (H.265) / H.264**，支持原生 2.8K 120Hz ProMotion。
- **AMD / NVIDIA / Intel 显卡硬件编码 + HDR 色彩校正**：双线程并行管线（CPU C-SIMD 色彩转换 + GPU `hevc_amf` / `h264_amf` 硬件编码），自动检测 Windows HDR 线性画面并精确还原 BT.709 sRGB 色彩，内置 10ms 末帧自动冲刷杜绝画面滞留。
- **Windows 独立 `.exe` 桌面客户端**：双击 `RemoteC.exe` 即开图形管理界面，显示电脑 IP、UDP/HTTPS 端口、PIN 码、二维码，并支持 **一键安装 `NT AUTHORITY\SYSTEM` 系统级开机服务**（自动放行 TCP 8765 / UDP 8766 防火墙，支持开机登录前连接与锁屏远程解锁）。
- **iPad 原生手势与键盘**：像素吸附双击打开应用、单指拖拽/滚屏一键切换、双指极速右键、双指意图锁定平滑滚动、双指锚点缩放（1x–4x）、三指 Windows 快捷键，原生支持妙控键盘/蓝牙键盘与中文输入。

---

## 一、Windows 电脑端使用

1. **直接运行独立客户端**：双击 `dist\RemoteC.exe`（或在 GitHub Actions 下载 `RemoteC.exe`）。
2. 在窗口中可查看局域网 IP、访问 PIN 和二维码，点击 **「安装系统级开机服务（锁屏解锁）」** 即可开机后台常驻并放行防火墙端口 `TCP 8765` + `UDP 8766`。
3. 如需在本地重新打包 `.exe`：双击 [build_exe.bat](build_exe.bat)。

---

## 二、通过 GitHub Actions 云端一键构建 `.ipa` + `.exe`

项目已内置 [.github/workflows/build-all.yml](.github/workflows/build-all.yml)，推送到 GitHub 后会自动并行编译双端成品：
- **macOS 云端构建**：自动运行 XcodeGen + `xcodebuild` 生成 **`RemoteC-iPadOS-unsigned.ipa`**（无需购买 Mac）。
- **Windows 云端构建**：自动编译前端并运行 PyInstaller 生成独立 **`RemoteC.exe`**。
- 推送 `v*` 标签（如 `git tag v2.0.0 && git push origin v2.0.0`）会自动发布包含 `.ipa` 和 `.exe` 的 GitHub Release。

详细 iPad 侧载安装步骤（Sideloadly / AltStore / Xcode）见 [ios-app/README.md](ios-app/README.md)。
