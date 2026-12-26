# RemoteC Native iPadOS App（原生 120Hz 硬件直出 + UDP 极速协议）

这是 RemoteC 的原生 SwiftUI / UIKit iPadOS 客户端，彻底绕过浏览器限制：
- **底层传输**：Apple `Network.framework` 原生 UDP（`.interactiveVideo` QoS，端口 `8766`），零 TCP 队头阻塞。
- **硬件解码与呈现**：`AVSampleBufferDisplayLayer` + `VideoToolbox` 原生零拷贝硬解 **HEVC (H.265) / H.264**，支持原生 **2.8K (`2880×1800`) @ 120Hz ProMotion**。
- **操控体验**：原生 UIKit 多点触控（双击像素吸附、单指拖拽/滚屏一键切换、双指极速右键、双指意图锁定滚动、双指中心点缩放、三指系统手势），原生支持 iPad 妙控键盘 / 蓝牙键盘与中文输入。

---

## 方式一：没有 Mac（在 Windows 11 上通过 GitHub 云编译 + 侧载安装）

1. 将本项目上传到你自己的 GitHub 仓库（公开或私有仓库均可，GitHub Actions 免费提供 macOS 编译额度）。
2. 打开 GitHub 仓库的 **Actions** → 选择 **Build RemoteC iPadOS IPA** → 点击 **Run workflow**（或 push `ios-app/` 自动触发）。
3. 等待约 2 分钟编译完成，在下方 **Artifacts** 下载 **`RemoteC-iPadOS-IPA`**，解压得到 `RemoteC-iPadOS-unsigned.ipa`。
4. 在 Windows 11 上安装免费签名工具 **[Sideloadly](https://sideloadly.io/)**（或 **AltStore / SideStore**）：
   - 用数据线连接 iPad 到电脑；
   - 打开 Sideloadly，拖入 `RemoteC-iPadOS-unsigned.ipa`，输入 Apple ID 点 **Start** 即可安装到 iPad；
   - 首次打开前，在 iPad **设置 → 通用 → VPN 与设备管理** 中点击信任你的开发者证书即可直接运行！

---

## 方式二：有 Mac + Xcode（直接真机编译）

```bash
brew install xcodegen
cd ios-app
xcodegen generate
open RemoteC.xcodeproj
```
在 Xcode 中：
1. 选中 **RemoteC** Target → **Signing & Capabilities** → 选择你的 Apple ID Team。
2. 顶部设备选择你的 iPad，按 `Cmd + R` 一键编译运行到 iPad！

---

## 连接电脑说明

1. 在 Windows 电脑上双击项目根目录的 `install_service.bat`（会自动放行 **TCP 8765** 与 **UDP 8766** 端口并启动 120FPS AMD 硬件编码服务）。
2. 在 iPad 打开 **RemoteC Native** App：
   - **电脑 IP**：填入电脑局域网 IP（如 `10.110.163.80`）或外出时的 Tailscale IP；
   - **端口**：`8765`（HTTPS 鉴权）；
   - **PIN**：电脑 `config.json` 中的访问 PIN；
   - **编码**：推荐 **`HEVC`**（2.8K 极清且 UDP 包量减半，丢包率更低）或 **`H.264`**（极速 120FPS）。
3. 点击 **连接电脑** 即可进入原生 120Hz 全屏操控！
