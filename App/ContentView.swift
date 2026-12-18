import SFTCore
import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var discovery = SwitchDiscovery()
    @StateObject private var session = StreamSession()

    @State private var manualIP = ""
    @State private var aspectMode: VideoAspectMode = .fit
    @State private var showStatsHUD = false
    @State private var hasAutoScanned = false

    var body: some View {
        Group {
            if session.isStreaming {
                PlayerView(
                    session: session,
                    aspectMode: $aspectMode,
                    showStatsHUD: $showStatsHUD
                )
            } else {
                HomeView(
                    discovery: discovery,
                    session: session,
                    manualIP: $manualIP
                )
            }
        }
        .onAppear {
            if manualIP.isEmpty {
                manualIP = session.lastConnectedIP
            }
            refreshDiscovery()
        }
        .onDisappear {
            discovery.stopBeaconListener()
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                if !session.isStreaming {
                    refreshDiscovery()
                }
            case .background:
                if session.isStreaming {
                    session.disconnect()
                }
                discovery.stopBeaconListener()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .onChange(of: session.isStreaming) { streaming in
            if !streaming && scenePhase == .active {
                refreshDiscovery()
            }
        }
    }

    private func refreshDiscovery() {
        discovery.startBeaconListener()
        if !session.lastConnectedIP.isEmpty {
            discovery.probeHost(session.lastConnectedIP)
        }
        if !hasAutoScanned && discovery.devices.isEmpty {
            hasAutoScanned = true
            discovery.scanLocalSubnet()
        }
    }
}

private struct HomeView: View {
    @ObservedObject var discovery: SwitchDiscovery
    @ObservedObject var session: StreamSession
    @Binding var manualIP: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                headerSection

                if !session.lastConnectedIP.isEmpty {
                    quickConnectSection
                }

                discoveredSection

                manualConnectSection

                tipsSection
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 56)
        }
        .background(Color.black.ignoresSafeArea())
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Switch Frame Tap")
                .font(.largeTitle.bold())
            Text("无线接收 Nintendo Switch 串流画面（SFTR v2 · 最高 1080p60）")
                .font(.title3)
                .foregroundStyle(.secondary)
            if let localIP = discovery.localIPv4 {
                Text("Apple TV 本机 IP：\(localIP)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var quickConnectSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("上次连接")
                .font(.headline)
                .foregroundStyle(.secondary)

            Button {
                session.connect(to: session.lastConnectedIP)
            } label: {
                HStack(spacing: 16) {
                    Image(systemName: "play.tv.fill")
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("立即连接 \(session.lastConnectedIP)")
                            .font(.title3.weight(.semibold))
                        Text(discovery.lastKnownHostOnline ? "在线 · TCP 端口 9950" : "TCP 端口 9950")
                            .font(.caption)
                            .foregroundStyle(discovery.lastKnownHostOnline ? .green : .secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
        }
    }

    private var discoveredSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("局域网设备")
                    .font(.headline)
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    discovery.scanLocalSubnet()
                } label: {
                    HStack(spacing: 10) {
                        if discovery.isScanningSubnet {
                            ProgressView()
                        } else {
                            Image(systemName: "dot.radiowaves.left.and.right")
                        }
                        Text(discovery.isScanningSubnet ? "正在扫描 /24 网段…" : "扫描局域网")
                    }
                }
                .disabled(discovery.isScanningSubnet)
            }

            if discovery.devices.isEmpty {
                Text("暂未收到 Switch 广播，可点击右侧「扫描局域网」或直接输入 Switch IP 地址。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(discovery.devices) { device in
                        Button {
                            session.connect(to: device.ip)
                        } label: {
                            HStack(spacing: 16) {
                                Image(systemName: "gamecontroller.fill")
                                    .font(.title2)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(device.ip)
                                        .font(.title3.weight(.semibold))
                                    Text("\(device.label) · 端口 \(device.port)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(device.viaBeacon ? "UDP 广播" : "TCP 探测")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 24)
                            .padding(.vertical, 16)
                        }
                    }
                }
            }
        }
    }

    private var manualConnectSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("手动输入 Switch IP")
                .font(.headline)
                .foregroundStyle(.secondary)

            HStack(spacing: 20) {
                TextField("例如 192.168.1.50", text: $manualIP)
                    .frame(maxWidth: 460)

                Button("连接") {
                    session.connect(to: manualIP)
                }
                .disabled(!SftProtocol.isValidIPv4(manualIP.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }

    private var tipsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("使用提示")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("1. 请在 Switch 的 Switch Frame Tap 中把 Connection 设为 Network，并确保两台设备在同一 5GHz Wi-Fi / 局域网内。")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("2. 播放时按遥控器「返回 / Menu」键可呼出控制菜单（静音、画面比例、统计信息、请求关键帧、断开）。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }
}

private struct PlayerView: View {
    @ObservedObject var session: StreamSession
    @Binding var aspectMode: VideoAspectMode
    @Binding var showStatsHUD: Bool

    @State private var showOverlay = false

    var body: some View {
        ZStack {
            VideoSurfaceView(renderer: session.videoRenderer, aspectMode: aspectMode)
                .ignoresSafeArea()

            if showStatsHUD {
                statsHUD
            }

            if !session.stats.consoleBannerHead.isEmpty {
                consoleBanner
            } else if session.stats.decodedFrames == 0 {
                waitingOverlay
            }

            if showOverlay {
                controlOverlay
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onExitCommand {
            withAnimation(.easeInOut(duration: 0.18)) {
                showOverlay.toggle()
            }
        }
        .onPlayPauseCommand {
            session.toggleMute()
        }
    }

    private var waitingOverlay: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(session.stats.statusText)
                .font(.title3.weight(.medium))
            if !session.activeHost.isEmpty {
                Text("目标：\(session.activeHost):9950")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Button("断开返回") {
                session.disconnect()
            }
            .padding(.top, 12)
        }
        .padding(36)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
    }

    private var consoleBanner: some View {
        VStack(spacing: 10) {
            Text(session.stats.consoleBannerHead)
                .font(.title2.bold())
            if !session.stats.consoleBannerDetail.isEmpty {
                Text(session.stats.consoleBannerDetail)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(32)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private var statsHUD: some View {
        VStack {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(session.stats.transport) · \(session.stats.resolutionText)")
                    Text(String(format: "%.1f fps · %.2f Mbps · 编码延迟 %.1f ms", session.stats.fps, session.stats.mbps, session.stats.consoleAgeMs))
                    Text("丢帧 \(session.stats.droppedFrames) · 重置 \(session.stats.queueResets) · 音频缓冲 \(session.stats.audioQueuedBuffers)")
                    if !session.stats.renderError.isEmpty {
                        Text("解码错误：\(session.stats.renderError)")
                            .foregroundStyle(.red)
                    }
                }
                .font(.caption.monospacedDigit())
                .padding(14)
                .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
                Spacer()
            }
            Spacer()
        }
        .padding(36)
        .allowsHitTesting(false)
    }

    private var controlOverlay: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                Text("串流控制 · \(session.activeHost)")
                    .font(.title2.bold())

                Text("\(session.stats.resolutionText) · \(String(format: "%.1f fps", session.stats.fps)) · \(session.stats.statusText)")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 20) {
                    Button {
                        session.toggleMute()
                    } label: {
                        Label(
                            session.stats.isMuted ? "取消静音" : "静音",
                            systemImage: session.stats.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
                        )
                    }

                    Button {
                        aspectMode = (aspectMode == .fit) ? .fill : .fit
                    } label: {
                        Label(aspectMode.rawValue, systemImage: "aspectratio")
                    }

                    Button {
                        showStatsHUD.toggle()
                    } label: {
                        Label(showStatsHUD ? "隐藏统计" : "显示统计", systemImage: "chart.bar")
                    }

                    Button {
                        session.requestKeyframe()
                        showOverlay = false
                    } label: {
                        Label("刷新画面", systemImage: "arrow.clockwise")
                    }
                }

                HStack(spacing: 20) {
                    Button("继续观看") {
                        showOverlay = false
                    }

                    Button("断开连接", role: .destructive) {
                        session.disconnect()
                    }
                }
            }
            .padding(44)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
        }
    }
}
