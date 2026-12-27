# Z录相机（ZCam）

> **免费的原生 iPhone + Mac 4K60 直录工具**——把 iPhone 拍到的 4K 画面通过 USB-C（或 Wi-Fi）实时传到 Mac 直接落盘保存，**0 MB 写入 iPhone 机身存储**，剪映 / Final Cut Pro / DaVinci Resolve 免转码直剪。

## 核心特性

- **0 MB 占用 iPhone 存储**：视频硬件 HEVC 编码后直接流式写盘到 Mac，不再担心手机爆内存和事后导素材。
- **USB-C 有线优先 + Wi-Fi 自动回退**：基于 macOS `usbmuxd` 直连通道，实测 iPhone 16 Pro **4K 60fps @ 80 Mbps** 稳定 **0 丢帧、0 ms 队列积压**，同时给手机供电；未插线时自动通过 Bonjour（`_zcam._tcp`）发现局域网设备。
- **独立物理镜头直控**：默认调用物理单摄（`0.5×` 超广角 / `1× & 2×` 主摄 / `5×` 潜望长焦）——
  - 靠近拍桌面/硬件绝不触发自动微距跳镜头（可按需手动开启自动微距）
  - 原生支持**手动对焦滑块**与点击对焦/锁焦
  - 原生支持 **50 Hz 防频闪快门**（锁定 `1/50s` 或 `1/100s`，EV 滑块自动联动 ISO），消除台灯/补光灯滚动条纹
  - 室内灯光下稳定调用真 5× 光学长焦
- **防崩盘 2 秒分段写入**：采用直通（Passthrough，零二次转码）Fragmented MOV，每 2 秒落盘一个完整片段；录制中拔线、来电、切后台或进程意外中断时，已录内容完整可播，恢复后自动续录 `_part2.mov`。
- **桌面拍摄辅助**：九宫格、`9:16` 竖版安全框（横版一次拍完，方便同时裁竖版）、2×/4× 放大查焦、iPhone 息屏降温模式、剩余磁盘时长估算与低空间自动停录、录制后自动完整性校验。
- **Rec.709 8-bit SDR 输出**：避免 HDR/HLG 导入剪辑软件发灰过曝，直出即可剪辑。

## 系统要求

| 端 | 要求 |
|---|---|
| **Mac 端** | macOS 14.0+（Apple Silicon & Intel 通用） |
| **iPhone / iPad 端** | iOS / iPadOS 17.0+（推荐使用带 USB-C 的 iPhone 15 / 16 系列） |

## 下载与安装（普通用户）

- **Mac 版**：前往 [Releases](../../releases) 下载最新 `ZCam-v*-universal.dmg`，拖入「应用程序」文件夹即可使用。
- **iPhone 版**：通过 TestFlight 公开链接安装（见下载页 `docs/index.html`），或按下方从源码自行编译安装。

## 从源码编译（开发者）

### 1. 配置本机签名（仅需一次）

复制签名配置模板为本地文件（已被 `.gitignore` 忽略，不会上传到 Git）：

```zsh
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

编辑 `Config/Local.xcconfig`，填入你自己的 Apple 开发者 `DEVELOPMENT_TEAM` 和 Bundle ID 前缀：

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
ZCAM_BUNDLE_PREFIX = com.yourname
```

### 2. 编译安装

```zsh
# 编译并安装 Mac 端到 /Applications/Z录相机.app
./Scripts/build_mac.sh --install

# 编译并安装 iPhone 端到 USB 连接的 iPhone
./Scripts/install_iphone.sh

# 运行协议与解析单元测试
xcodebuild -project ZCam.xcodeproj -scheme ZCamTests -destination 'platform=macOS' test
```

> 修改 `project.yml` 后，如已安装 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`），脚本会自动重新生成 `ZCam.xcodeproj`；未修改 `project.yml` 时可直接双击打开仓库内已生成的 `ZCam.xcodeproj`。

### 3. 打包公开发布版（通用架构 DMG + 苹果公证）

详细发布流程（GitHub Releases、Apple 公证、TestFlight 公开链接、GitHub Pages 下载官网）请见 [PUBLISHING.md](PUBLISHING.md)。

```zsh
./Scripts/release_mac_dmg.sh --notarize-profile ZCamNotary
```

## 快捷键（Mac 端）

| 快捷键 | 功能 |
|---|---|
| `空格` | 开始 / 停止录制 |
| `F` | 锁定 / 解锁对焦 |
| `1` / `2` / `3` / `4` | 切换镜头焦段（`0.5×` / `1×` / `2×` / `5×`） |
| `G` | 显示 / 隐藏九宫格 |
| `Z` | 放大查焦（`1×` → `2×` → `4×`） |
| `单击预览画面` | 对点击位置对焦（同时作为查焦放大中心） |

## 目录结构

```text
├── Shared/        双端共用二进制帧协议、模型、TCP 流服务与 VideoToolbox HEVC 编码器
├── macOS/         Mac 端核心（usbmuxd 发现、Bonjour、直通分段写盘、文件校验）与 SwiftUI 界面
├── iOS/           iPhone 端物理镜头控制器、48 kHz 音频采集与息屏界面
├── Tools/         headless 自动化测试录制客户端（zcamrec）与模拟发送器（zcammock）
├── Tests/         协议编解码单元测试（ZCamTests）
├── Scripts/       Mac 编译安装、iPhone 真机安装、通用架构 DMG 公证发布脚本
├── Config/        Xcode 配置（公开默认 + 被忽略的本地私有签名配置）
└── docs/          单页下载官网（可直接通过 GitHub Pages / Cloudflare Pages 上线）
```

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
