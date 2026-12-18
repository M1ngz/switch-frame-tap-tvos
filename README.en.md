# Switch Frame Tap for Apple TV (tvOS)

[简体中文](README.md) | [English](README.en.md)

A native Apple TV (tvOS 16+) client for wirelessly receiving low-latency video and audio from [`TomasUribe/switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap) running on a modded **Nintendo Switch / Switch Lite** (SFTR v2 protocol, up to 1080p60).

- **Hardware Video Decoding**: `AVSampleBufferDisplayLayer` + VideoToolbox H.264 decoding with host-clock-aligned timestamps, automatic flush recovery, and on-demand IDR keyframe requests (`SFTK`) on packet loss or resolution switches.
- **Low-Latency Audio**: `AVAudioEngine` 48 kHz stereo PCM playback with a shallow jitter buffer.
- **Zero-Friction Discovery & Reconnect**: Supports UDP `9951` beacon listening, automatic probing of the last connected IP on launch, `/24` LAN scanning (works without the paid multicast entitlement), `5s` idle read timeout auto-reconnect, and automatic disconnect when backgrounded or put to sleep to free console memory.
- **Free Apple ID Friendly**: Contains no restricted entitlements, making it compatible with free Apple ID signing and 7-day unattended auto-renewal via [`atvloadly`](https://github.com/bitxeno/atvloadly).
- **By Design**: Controller input forwarding (`SFTI`) is intentionally omitted — pair controllers directly to your Switch for the lowest possible input latency.

---

## 1. Switch Setup

1. Install [`switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap) (supporting SFTR v2) on your Atmosphère Switch / Switch Lite.
2. Set `connection = network` in `sdmc:/config/switch-frame-tap/config.ini` and reboot:
   ```ini
   connection = network
   ```
   > Optional settings in `config.ini` when playing on a TV with external controllers:
   > - `quality = high`: higher H.264 stream quality over Wi-Fi
   > - `memory_boost = 1`: locks memory clock to 1600 MHz while streaming to reduce frame drops in heavy titles
   > - `screen_off = 1`: turns off the handheld display while streaming to save battery and reduce heat (wakes on HOME or disconnect)
3. Network tips: Connect your Switch to **5 GHz Wi-Fi** (or Ethernet via a docked USB-C adapter) and wire your Apple TV via Ethernet if possible for minimal jitter.

---

## 2. Install on Apple TV

### Get the `.ipa`
- **Download Pre-built IPA (Recommended)**: Grab the latest `SwitchFrameTapTV-tvOS.ipa` from the [**Releases**](../../releases) page.
- **Self-Build via GitHub Actions (No Local Xcode Required)**: Fork this repository, then push a `v*` tag or run **Actions → Build tvOS IPA → Run workflow** manually (see [`.github/workflows/build-tvos.yml`](.github/workflows/build-tvos.yml)).
  ```bash
  git tag v1.0.3
  git push origin v1.0.3
  ```

### Deploy `atvloadly` for Sideloading & Auto-Renewal

> Using a dedicated secondary **free Apple ID** for signing is recommended.

#### Option A: Linux / NAS / Home Server via Docker (Recommended for 24/7 Auto-Renewal)

1. Install and start `avahi-daemon` on the host (required for mDNS discovery of Apple TV):
   - **Ubuntu / Debian**:
     ```bash
     sudo apt-get update && sudo apt-get install -y avahi-daemon
     sudo systemctl enable --now avahi-daemon
     ```
   - **OpenWrt**:
     ```bash
     opkg update && opkg install avahi-dbus-daemon
     /etc/init.d/avahi-daemon enable && /etc/init.d/avahi-daemon start
     ```
2. Start the included Docker Compose stack ([`deploy/atvloadly/docker-compose.yml`](deploy/atvloadly/docker-compose.yml)):
   ```bash
   cd deploy/atvloadly
   docker compose up -d
   ```
3. Open `http://<host-ip>:5533` in your browser.

#### Option B: macOS Desktop (macOS 15+)

```bash
brew install --cask bitxeno/tap/atvloadly
```

### Pair & Install

1. On Apple TV, open **Settings → Remotes and Devices → Remote App and Devices** and stay on the pairing screen (tvOS does not have a "Developer Mode" toggle like iOS).
2. Pair your Apple TV in `atvloadly` and sign in with your signing Apple ID (2FA code required once).
3. Upload the downloaded `SwitchFrameTapTV-tvOS.ipa` (or configure your GitHub Release feed in `atvloadly` for automatic updates and 7-day re-signing).
4. Consider disabling automatic tvOS system updates so major OS upgrades don't invalidate pairing.

---

## 3. Controls on Apple TV

- **Home Screen**: Automatically listens for beacons, probes the last connected Switch, and scans the `/24` subnet on launch; you can also trigger a manual scan or enter an IPv4 address directly.
- **While Streaming**:
  - **Back / Menu**: Open or dismiss the control overlay (Mute, Aspect Fit/Fill, Stats HUD, Request Keyframe, Disconnect).
  - **Play / Pause**: Quick mute / unmute.
  - **Background / Sleep**: Automatically disconnects to release capture memory on the Switch.
  - **Controllers**: Pair controllers directly to the **Switch** console.

---

## 4. Project Layout & Local Tests

```text
├── App/                              # tvOS app UI, renderers, and networking
│   ├── ContentView.swift             # Discovery home screen and player overlay
│   ├── StreamSession.swift           # Connection loop, receiver & decode threads
│   ├── VideoRenderer.swift           # AVSampleBufferDisplayLayer H.264 decoding
│   ├── AudioRenderer.swift           # AVAudioEngine 48 kHz stereo PCM output
│   ├── SftTcpSource.swift            # Low-latency POSIX TCP socket + keepalive
│   └── SwitchDiscovery.swift         # UDP 9951 beacon listener & /24 scanner
├── Packages/SFTCore/                 # Pure Swift SFTR v2 parser & VideoQueue
├── deploy/atvloadly/                 # Docker Compose template for auto-renewal
├── project.yml                       # XcodeGen project specification
└── .github/workflows/build-tvos.yml  # GitHub Actions CI build & release
```

Run the core protocol and queue unit tests on macOS:

```bash
cd Packages/SFTCore
swift test
```

## Credits

- [`TomasUribe/switch-frame-tap`](https://github.com/TomasUribe/switch-frame-tap) — Switch capture/encoding sysmodule and SFTR v2 protocol
- [`bitxeno/atvloadly`](https://github.com/bitxeno/atvloadly) — Unattended Apple TV sideloading and auto-renewal
