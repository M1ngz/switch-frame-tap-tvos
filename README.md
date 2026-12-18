# Switch Frame Tap for Apple TV (tvOS)

[简体中文](README.md) | [English](README.en.md)

适用于 Apple TV（tvOS 16+）的原生客户端，用于无线接收 **Nintendo Switch / Switch Lite** 上 [`TomasUribe/switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap) 的低延迟游戏画面与声音（SFTR v2 协议，最高 1080p60）。

- **硬件解码渲染**：`AVSampleBufferDisplayLayer` + VideoToolbox H.264 硬解，主时钟对齐时间戳；支持丢包 / 切分辨率 / 解码异常自动向 Switch 请求关键帧（`SFTK`）并恢复。
- **低延迟音频**：`AVAudioEngine` 48 kHz 立体声 PCM 直出，浅缓冲抗抖动防卡顿。
- **无感发现与自动重连**：同时支持 UDP `9951` 广播、打开首页自动探测上次 IP 与 `/24` 局域网扫描（解决免费签名无组播权限的问题）；支持 `5s` 空闲超时断线重连，退回桌面或休眠自动断开释放 Switch 内存。
- **免费 Apple ID 友好**：不包含付费开发者账号 Entitlements，可搭配 [`atvloadly`](https://github.com/bitxeno/atvloadly) 实现免 Xcode、7 天长期自动续签。
- **设计取舍**：暂不做手柄回传（`SFTI`），手柄直接配对连在 Switch 本机以保证最低输入延迟。

---

## 一、准备工作（Switch 端）

1. 在已刷大气层的 Switch / Switch Lite 上安装 [`switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap)（需支持 SFTR v2 协议）。
2. 将 `sdmc:/config/switch-frame-tap/config.ini` 中的连接模式设为网络模式并重启生效：
   ```ini
   connection = network
   ```
   > 接电视外接手柄游玩时，还可按需在 `config.ini` 中加入：
   > - `quality = high`：提高网络推流画质
   > - `memory_boost = 1`：推流期间锁定内存至 1600 MHz，减少高负载游戏掉帧
   > - `screen_off = 1`：推流时自动熄灭掌机屏幕省电降温（按 HOME 或断开即亮）
3. 网络建议：Switch 尽量连接 **5GHz Wi-Fi**（或底座接有线网口），Apple TV 建议接网线，以获得最低延迟与最少丢包。

---

## 二、安装到 Apple TV

### 1. 获取 `.ipa`
- **直接下载（推荐）**：前往本仓库 [**Releases**](../../releases) 页面下载最新的 `SwitchFrameTapTV-tvOS.ipa`。
- **自己构建（无需本地 Xcode）**：Fork 本仓库后，推送任意 `v*` 标签或在 **Actions → Build tvOS IPA → Run workflow** 手动触发云端打包（工作流位于 [`.github/workflows/build-tvos.yml`](.github/workflows/build-tvos.yml)）。
  ```bash
  git tag v1.0.3
  git push origin v1.0.3
  ```

### 2. 部署 `atvloadly` 安装与自动续签

> 建议专门使用一个**免费 Apple ID 小号**进行签名。

#### 方式 A：Linux / NAS / 软路由 Docker 部署（推荐，7×24 自动续签）

1. 确保宿主机已安装并运行 `avahi-daemon`（用于 mDNS 发现 Apple TV）：
   - **Ubuntu / Debian**：
     ```bash
     sudo apt-get update && sudo apt-get install -y avahi-daemon
     sudo systemctl enable --now avahi-daemon
     ```
   - **OpenWrt**：
     ```bash
     opkg update && opkg install avahi-dbus-daemon
     /etc/init.d/avahi-daemon enable && /etc/init.d/avahi-daemon start
     ```
2. 使用仓库内置的 Compose 配置（[`deploy/atvloadly/docker-compose.yml`](deploy/atvloadly/docker-compose.yml)）启动：
   ```bash
   cd deploy/atvloadly
   docker compose up -d
   ```
3. 浏览器打开 `http://<宿主机IP>:5533`。

#### 方式 B：macOS 桌面端（macOS 15+）

```bash
brew install --cask bitxeno/tap/atvloadly
```

#### 配对并安装

1. 在 Apple TV 上打开 **设置 → 遥控器与设备 → 遥控器 App 与设备**，停留在配对页面（tvOS 无需像 iOS 那样开启「开发者模式」）。
2. 在 `atvloadly` 中配对你的 Apple TV，并登录用于签名的 Apple ID（首次需要 2FA 验证码）。
3. 上传下载好的 `SwitchFrameTapTV-tvOS.ipa` 安装（也可配置 GitHub Release 源地址自动追踪更新与 7 天自动续签）。
4. 建议在 Apple TV 设置里关闭系统自动更新，避免大版本升级后需要重新配对。

---

## 三、Apple TV 遥控器操作

- **首页**：打开 App 自动监听广播并探测上次连接的 Switch 及 `/24` 网段在线设备；也可点击「扫描局域网」或手动输入 IP。
- **播放中**：
  - **返回 / Menu 键**：呼出或收起控制菜单（静音、适应屏幕/铺满裁切、显示统计 HUD、刷新画面、断开连接）。
  - **播放/暂停 键**：快速静音 / 取消静音。
  - **切出 App / 休眠**：自动断开连接，释放 Switch 端采集内存。
  - **手柄连接**：所有手柄直接连接 **Switch 本机** 游玩。

---

## 四、项目结构与本地测试

```text
├── App/                              # tvOS 应用界面、音视频渲染与网络传输
│   ├── ContentView.swift             # 首页设备发现与播放器控制层
│   ├── StreamSession.swift           # 会话重连与接收/解码线程调度
│   ├── VideoRenderer.swift           # AVSampleBufferDisplayLayer 硬解与恢复
│   ├── AudioRenderer.swift           # AVAudioEngine 48kHz PCM 输出
│   ├── SftTcpSource.swift            # 低延迟 POSIX TCP Socket 与 Keepalive
│   └── SwitchDiscovery.swift         # UDP 9951 广播监听与 /24 局域网扫描
├── Packages/SFTCore/                 # 纯 Swift 协议解析与队列包（可独立单测）
├── deploy/atvloadly/                 # Docker Compose 自动续签部署模板
├── project.yml                       # XcodeGen 工程描述文件
└── .github/workflows/build-tvos.yml  # GitHub Actions 自动打包与发布
```

在 macOS 上可直接运行核心协议与队列单元测试：

```bash
cd Packages/SFTCore
swift test
```

## 致谢

- [`TomasUribe/switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap) — Switch 端硬件采集编码与 SFTR v2 协议
- [`bitxeno/atvloadly`](https://github.com/bitxeno/atvloadly) — Apple TV 无感安装与自动续签工具
