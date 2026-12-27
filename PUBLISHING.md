# Z录相机 公开发布指南（GitHub + 公证 DMG + TestFlight + 下载官网）

本指南带你按顺序完成：**上传 GitHub → 上线免费下载官网 → 打包苹果公证版 Mac DMG → 发布 iOS TestFlight 公开链接**。全部流程仅需配置一次，后续更新版本只要 2 分钟。

---

## 一、上传代码到 GitHub

本目录已经初始化好干净的 Git 仓库（`Config/Local.xcconfig`、`Tools/bin/` 等私有或大文件均已自动忽略，不会泄漏你的 Team ID）。

1. 在 GitHub 新建一个空仓库（例如 `ZCam`，不要勾选自动生成 README / .gitignore）。
2. 在本目录（`Desktop/Z录相机/01_工程源码`）执行：

```zsh
git remote add origin https://github.com/<你的GitHub用户名>/ZCam.git
git push -u origin main
```

---

## 二、30 秒上线免费下载官网（GitHub Pages / Cloudflare Pages）

官网源码已放在本仓库的 `docs/` 目录（纯静态 HTML/CSS/JS，无任何海外 CDN 依赖，国内打开极快）：

- **方式 A（GitHub Pages，最简单）**：
  1. 进入你的 GitHub 仓库 → **`Settings` → `Pages`**
  2. `Source` 选 `Deploy from a branch`，Branch 选 **`main`**，目录选 **`/docs`**，点 `Save`
  3. 约 1 分钟后即可访问：`https://<你的用户名>.github.io/ZCam/`
- **方式 B（Cloudflare Pages，国内访问更快且可绑自定义域名）**：
  1. 登录 Cloudflare → `Workers & Pages` → 连接你的 GitHub 仓库
  2. 构建命令留空，输出目录填 **`docs`**，点击部署即可免费获得 HTTPS 域名。

> **更新下载链接只需改一个文件**：编辑 `docs/config.js`，填入你的 GitHub 仓库地址、`.dmg` 下载直链、国内镜像链接（蓝奏云 / 123云盘 / 夸克网盘）以及 TestFlight 公开链接，提交推送后官网会自动生效。

---

## 三、打包并公证对外发布的 Mac 版 `.dmg`（让所有人双击直接打开）

直接把开发版 `.app` 发给别人会被 macOS Gatekeeper 提示“已损坏”。用你的付费开发者账号做一次公证后，任何人的 Mac 下载后都能像正规软件一样双击运行。

### 一次性准备工作（约 3 分钟）

1. **生成 `Developer ID Application` 证书**：
   - 打开 Xcode → `Settings`（`⌘,`）→ `Accounts` → 选中你的付费账号 → 点 **`Manage Certificates…`** → 点左下角 **`+`** → 选 **`Developer ID Application`**。
2. **创建 App 专用密码并存进本机钥匙串**：
   - 访问 [account.apple.com](https://account.apple.com) → 登录与安全性 → **App 专用密码** → 生成一个名为 `ZCamNotary` 的专用密码。
   - 在终端执行一次（替换成你的 Apple ID、Team ID 和刚生成的专用密码）：
     ```zsh
     xcrun notarytool store-credentials "ZCamNotary" \
       --apple-id "你的AppleID邮箱" \
       --team-id "你的TeamID" \
       --password "xxxx-xxxx-xxxx-xxxx"
     ```

### 以后每次发版只需一行命令

```zsh
./Scripts/release_mac_dmg.sh --notarize-profile ZCamNotary
```

脚本会自动完成：
1. 编译 Apple Silicon (`arm64`) + Intel (`x86_64`) 双架构通用版；
2. 使用 `Developer ID Application` + Hardened Runtime 签名；
3. 打包 `ZCam-v1.0.0-universal.dmg` 并提交苹果公证 + 装订票据（staple）；
4. 输出 `ZCam-v1.0.0-universal.dmg` 和 `.sha256` 到 `02_安装包/`。

随后到 GitHub 仓库 → **Releases → Draft a new release**（标签例如 `v1.0.0`），把 `.dmg` 和 `.sha256` 拖进去发布即可；顺手把这不到 2 MB 的 `.dmg` 传一份到 123云盘 / 蓝奏云填到 `docs/config.js` 的 `macMirrorUrl`，方便国内打不开 GitHub 的 B 站观众秒下。

---

## 四、上架 iPhone 版到 TestFlight（公开链接，最多 10,000 人）

1. 登录 [App Store Connect](https://appstoreconnect.apple.com) → **App → `+` 新建 App**：
   - 平台选 **iOS**
   - 名称填 **Z录相机**（若重名可填 `Z录相机 - 4K直录`）
   - 套装 ID（Bundle ID）选你在 `Config/Local.xcconfig` 中配置的 iOS 套装 ID（形如 `com.yourname.zcam`；若列表里还没有，先去 Apple Developer → Identifiers 注册一次）
   - SKU 填 `zcam-ios-001`
2. 在 Xcode 中打开 `ZCam.xcodeproj`：
   - 顶部左侧 Scheme 选 **`ZCamPhone`**，设备选 **`Any iOS Device (arm64)`**
   - 菜单栏点 **`Product` → `Archive`**
   - 归档完成后点击 **`Distribute App` → `TestFlight & App Store` → `Upload`** 上传。
3. 回到 App Store Connect → **TestFlight** 标签页：
   - 等待约 5–10 分钟构建处理完成，点击「管理出口合规」确认无特殊加密（`Info.plist` 已设置 `ITSAppUsesNonExemptEncryption = false`，一般会自动跳过）
   - 在左侧 **外部测试** 新建群组（如「公开测试」）→ 添加构建并提交 **Beta App 审核**（首次约 24–48 小时，测试说明写明：“本应用配合 Mac 端 Z录相机使用，通过 USB-C 或局域网实时传输 4K 视频流到 Mac 录制”）
   - 过审后打开 **「启用公开链接」**，复制形如 `https://testflight.apple.com/join/xxxxxxxx` 的链接填进 `docs/config.js` 的 `testflightUrl` 并推送，官网上的 iPhone 安装按钮立即生效！

> 提醒：每个 TestFlight 构建有效期 90 天，到期前把 `project.yml` 里的 `CURRENT_PROJECT_VERSION` 加 1，重新 Archive 上传一次即可无感续期。
