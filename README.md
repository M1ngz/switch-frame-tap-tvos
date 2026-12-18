# Switch Frame Tap for Apple TV (tvOS)

适用于 Apple TV（tvOS 16+）的原生客户端，用于无线接收刷好大气层的 **Switch / Switch Lite** 上 [`TomasUribe/switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap) 的低延迟画面与声音（SFTR v2 协议，最高 1080p60）。

- **画面解码**：`AVSampleBufferDisplayLayer` + VideoToolbox H.264 硬件解码，低缓冲防花屏队列（丢包/切分辨率自动向 Switch 请求关键帧 `SFTK`）。
- **声音输出**：`AVAudioEngine` 48 kHz 立体声 PCM 低延迟直出。
- **双模式发现**：自动监听 UDP `9951` 广播，并支持一键扫描当前 `/24` 局域网（解决免费 Apple ID 签名无组播权限时无法自动发现的问题）及手动输入 IP。
- **零限制权限**：不包含任何需付费开发者账号的 Entitlements，可直接配合免费 Apple ID + [`atvloadly`](https://github.com/bitxeno/atvloadly) 实现长期自动续签。

---

## 一、Switch 端准备

1. 确保 Switch / Switch Lite 已安装大气层与 `switch-frame-tap`（sysmodule + 特斯拉/配置工具）。
2. 在 Switch 端将 `switch-frame-tap` 的连接方式（`connection`）设置为 **Network**（不要选 USB），并重启生效。
   - 若接电视用外接手柄游玩，可在 `sdmc:/config/switch-frame-tap/config.ini` 中按需补充 `quality = high`、`memory_boost = 1`、`screen_off = 1`（推流时自动熄灭掌机屏幕省电降温）。
3. 尽量让 Switch 连接 **5GHz Wi-Fi**（或通过 USB-C 转网口接有线），Apple TV 建议接网线，以获得最低延迟与最少丢帧。
4. 记录 Switch 当前局域网 IP（可在 Switch 系统设置 → 互联网里查看，或在 Apple TV 端直接自动探测 / 点「扫描局域网」）。

---

## 二、通过 GitHub Actions 云端打包 `.ipa`

本仓库已内置工作流 [`.github/workflows/build-tvos.yml`](.github/workflows/build-tvos.yml)，无需在本机安装 Xcode：

1. 在 GitHub 上新建一个仓库（公开或私有均可），将本项目代码推送上去：
   ```bash
   git remote add origin <你的仓库地址>
   git push -u origin main
   ```
2. 推送一个 tag（推荐，这样会自动生成 Release 方便 `atvloadly` 自动拉取更新）：
   ```bash
   git tag v1.0.3
   git push origin v1.0.3
   ```
   （也可以直接在 GitHub 网页端 **Actions → Build tvOS IPA → Run workflow**，勾选 `create_release = true` 手动触发。）
3. 等待几分钟构建完成后，在仓库的 **Releases** 页面即可看到 `SwitchFrameTapTV-tvOS.ipa`。

---

## 三、部署 `atvloadly` 实现 Apple TV 长期自动续签

> 建议专门新注册一个**免费 Apple ID 小号**用于签名，避免使用主力账号触发风控。

### 方式 A：家里有 Linux 主机 / NAS / 软路由（Docker 常驻自动续签，最推荐）

1. 在宿主机安装并启动 `avahi-daemon`（mDNS 发现 Apple TV 必需）：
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
2. 启动本仓库自带的 Docker Compose 配置（位于 `deploy/atvloadly/docker-compose.yml`）：
   ```bash
   cd deploy/atvloadly
   docker compose up -d
   ```
3. 浏览器打开 `http://<宿主机IP>:5533`。

### 方式 B：macOS 桌面端（macOS 15+）

```bash
brew install --cask bitxeno/tap/atvloadly
```

打开 `atvloadly` 即可（仅在 Mac 开机且与 Apple TV 在同一局域网时执行自动续签）。

### 配对 Apple TV 与安装 App

1. 在 Apple TV 上打开 **设置 → 遥控器与设备 → 遥控器 App 与设备**，停留在配对页面（tvOS 无需像 iOS 那样手动开启「开发者模式」）。
2. 在 `atvloadly` 网页端/客户端中找到你的 `Apple TV` 完成配对，并登录你的 Apple ID 小号（需要手机收一次 2FA 验证码）。
3. 选安装 App：
   - 可以直接上传从 GitHub Releases 下载的 `SwitchFrameTapTV-tvOS.ipa`，**或者**直接填入你的 GitHub 仓库 Release 源地址让 `atvloadly` 自动追踪更新并自动 7 天续签。
4. 建议在 Apple TV 设置里关闭系统自动更新，避免系统大版本升级后需要重新配对。

---

## 四、Apple TV 遥控器操作

- **首页**：打开 App 会自动探测上次连接的设备与局域网 `/24` 网段；也可点击「上次连接」或手动输入 IP 连接。
- **播放中**：
  - 按遥控器 **返回 / Menu** 键：呼出/收起控制菜单（静音、适应屏幕/铺满裁切、显示延迟统计 HUD、刷新关键帧、断开）。
  - 按遥控器 **播放/暂停** 键：快速静音 / 取消静音。
  - 退回 Apple TV 桌面或休眠时会自动断开串流，释放 Switch 端内存。
  - 手柄直接配对连在 **Switch** 本机即可正常游玩。
