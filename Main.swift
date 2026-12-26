import AppKit
import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI
import SystemConfiguration

@MainActor final class BroadcastModel: ObservableObject {
    @Published var running = false
    @Published var tone = false
    @Published var monitor = true
    @Published var delay = 250.0
    @Published var correction = 0.0
    @Published var clients = 0
    @Published var urls: [URL] = []
    @Published var message = ""
    @Published var connectMusic = true
    @Published var remoteControl = false
    @Published private(set) var liveDevices: [LiveDevice] = []
    @Published private(set) var calibrationMessage = ""
    @Published private(set) var calibrating = false
    @Published private(set) var playbackDelay = 250.0
    @Published var onlineLyrics = UserDefaults.standard.bool(forKey: "onlineLyrics") {
        didSet {
            UserDefaults.standard.set(onlineLyrics, forKey: "onlineLyrics")
            server?.player?.setOnlineLyrics(onlineLyrics)
        }
    }
    @Published var roomName = UserDefaults.standard.string(forKey: "roomName") ?? "LanCast" {
        didSet { UserDefaults.standard.set(roomName, forKey: "roomName") }
    }
    @Published private(set) var masterVolume = (UserDefaults.standard.object(forKey: "masterVolume") as? Int ?? 100).clampedVolume {
        didSet { UserDefaults.standard.set(masterVolume, forKey: "masterVolume") }
    }
    private var audio: BroadcastAudio?
    private var server: CastServer?
    private var addressTimer: Timer?
    private var activity: NSObjectProtocol?
    private var calibration: Task<Void, Never>?
    private var profileKey: String?
    private var profiles: [String: Double] = [:]
    private var foregroundProfileKey: String? { profileKey.map { "foreground.v1." + $0 } }
    private static let preferredPort: UInt16 = 51942

    private var joinToken: String {
        if let stored = UserDefaults.standard.string(forKey: "joinToken"), stored.count == 64,
           stored.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return stored }
        let token = CastServer.newToken()
        UserDefaults.standard.set(token, forKey: "joinToken")
        return token
    }

    func resetJoinLink() {
        guard !running else { return }
        UserDefaults.standard.removeObject(forKey: "joinToken")
        message = "旧链接已失效，下次广播请重新扫码。"
    }

    func start() {
        guard !running else { return }
        message = ""
        do {
            // Older measurements used the browser's default jitter buffer.
            profileKey = (monitor ? monitorOutputUID() : nil).map { "acousticRoutes.v2.\($0).\(Int(correction))" }
            profiles = [:]
            if let profileKey, let saved = UserDefaults.standard.dictionary(forKey: profileKey) as? [String: Double] {
                profiles = saved.filter { CastServer.isDeviceID($0.key) && AcousticTiming.routeRange.contains($0.value) }
            }
            playbackDelay = AcousticTiming.target(atLeast: delay, routes: profiles.values)
            let music = connectMusic && !tone ? MusicPlayer(allowControls: remoteControl, onlineLyrics: onlineLyrics) : nil
            let name = String(roomName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
            let foreground = foregroundProfileKey.flatMap { UserDefaults.standard.dictionary(forKey: $0) as? [String: Double] } ?? [:]
            let transport = try CastServer(player: music, volume: masterVolume, roomName: name.isEmpty ? "LanCast" : name,
                                           delay: playbackDelay, token: joinToken, port: Self.preferredPort, acousticRoutes: profiles,
                                           foregroundCorrections: foreground.filter { CastServer.isDeviceID($0.key) && (-150...150).contains($0.value) })
            server = transport
            transport.onVolume = { [weak self, weak transport] _ in
                Task { @MainActor in
                    if let transport, self?.server === transport { self?.masterVolume = transport.masterVolume }
                }
            }
            let stream = BroadcastAudio(server: transport, localCorrection: correction, monitor: monitor)
            audio = stream
            try stream.start(tone: tone) { [weak self, weak transport] in
                Task { @MainActor in
                    guard let self, let transport, self.server === transport else { return }
                    self.stop(message: "音频输出已变化，请重新开始广播。")
                }
            }
            transport.onCount = { [weak self, weak transport] number in
                Task { @MainActor in
                    if self?.server === transport { self?.clients = number }
                }
            }
            try transport.start { [weak self, weak transport] port in
                Task { @MainActor in
                    guard let self, let transport, self.server === transport else { return }
                    let token = transport.token
                    let instance = ObjectIdentifier(transport)
                    self.updateAddresses(port, token: token)
                    self.addressTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, self.server.map(ObjectIdentifier.init) == instance else { return }
                            self.updateAddresses(port, token: token)
                        }
                    }
                }
            } onError: { [weak self, weak transport] error in
                Task { @MainActor in
                    guard let self, let transport, self.server === transport else { return }
                    self.stop(message: error.localizedDescription)
                }
            }
            running = true
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "LanCast live audio")
            music?.start()
        } catch {
            stop(message: error.localizedDescription)
        }
    }

    private func updateAddresses(_ port: UInt16, token: String) {
        let addresses = localIPv4()
        let host = SCDynamicStoreCopyLocalHostName(nil) as String?
        let entries = (addresses.isEmpty ? [] : (host.map { [$0 + ".local"] } ?? [])) + addresses
        let next = entries.compactMap { URL(string: "http://\($0):\(port)/\(token)/") }
        if urls != next { urls = next }
    }

    var networkMessage: String {
        guard running else { return "" }
        guard let first = urls.first else { return "未找到局域网地址，请连接 Wi-Fi 或有线网络。" }
        return first.port == Int(Self.preferredPort) ? "" : "固定端口被占用，本次请重新扫码。"
    }

    func stop(message: String = "") {
        cancelCalibration()
        addressTimer?.invalidate()
        addressTimer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        audio?.stop()
        audio = nil
        server?.player?.stop()
        server?.stop()
        server = nil
        running = false
        urls = []
        clients = 0
        liveDevices = []
        self.message = message
    }

    func setMasterVolume(_ value: Double) {
        masterVolume = Int(value.rounded()).clampedVolume
        server?.setMasterVolume(masterVolume)
    }

    func refreshLiveDevices() {
        let devices = server.map { ($0.foregroundDevices + $0.live.devices).sorted { ($0.code, $0.id) < ($1.code, $1.id) } } ?? []
        if devices != liveDevices { liveDevices = devices }
    }

    func cancelCalibration() { calibration?.cancel() }

    func clearCalibration(_ device: LiveDevice) {
        if device.foreground == true {
            guard calibration == nil, let server, server.setForegroundCorrection(id: device.id, value: nil) else { return }
            rememberForeground(device, server: server, value: nil)
            calibrationMessage = "已清除这台设备的出声补偿。"
            refreshLiveDevices()
            return
        }
        guard calibration == nil, let server, let id = UInt64(device.id) else { return }
        var remaining = profiles
        remaining.removeValue(forKey: device.device)
        let target = AcousticTiming.target(atLeast: delay, routes: remaining.values)
        guard server.setAlignment(id: id, route: nil, delay: target) else {
            calibrationMessage = Self.deviceLost.localizedDescription
            return
        }
        server.rememberAcoustics(device.device, route: nil)
        profiles = remaining
        if let profileKey { UserDefaults.standard.set(profiles, forKey: profileKey) }
        playbackDelay = target
        calibrationMessage = "已清除这台设备的出声补偿。"
        refreshLiveDevices()
    }

    func calibrate(_ device: LiveDevice, recheck: Bool) {
        if device.foreground == true { calibrateForeground(device); return }
        guard calibration == nil, running, monitor, let server, let audio, let id = UInt64(device.id) else { return }
        guard masterVolume >= 12 else {
            calibrationMessage = "请先将总音量调到两台设备都能听清。"
            return
        }
        calibrating = true
        calibrationMessage = "正在准备麦克风……"
        calibration = Task {
            defer { calibrating = false; calibration = nil }
            var verified: Double?
            var comparison: String?
            do {
                let permitted: Bool
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: permitted = true
                case .notDetermined: permitted = await AVCaptureDevice.requestAccess(for: .audio)
                default: permitted = false
                }
                try Task.checkCancellation()
                guard permitted else { throw AudioFailure("请在「系统设置 → 隐私与安全性 → 麦克风」允许 LanCast 后重试。") }
                calibrationMessage = "第一轮测量。现在可以锁屏，请保持设备位置不变。"
                let before = try await measure(server, audio: audio, id: id, lead: 2800, quiet: 1240)
                let after = try await align(before, device: device, id: id, server: server, audio: audio)
                let result = "校准完成：\(Self.describe(before.difference)) → \(Self.describe(after))。"
                calibrationMessage = result
                guard recheck else { return }
                verified = after
                let clock = ContinuousClock()
                let started = clock.now
                for minute in [1, 5] {
                    comparison = nil
                    calibrationMessage += "保持锁屏，预计在第 \(minute) 分钟再次响起测试音。"
                    try await clock.sleep(until: started.advanced(by: .seconds(minute * 60)))
                    try Task.checkCancellation()
                    guard self.server === server else { throw Self.deviceLost }
                    guard masterVolume >= 12 else { throw AudioFailure("总音量过低，未能测量。") }
                    calibrationMessage = "正在测量锁屏 \(minute) 分钟后的出声差……"
                    let check = try await measure(server, audio: audio, id: id, lead: 690)
                    let change = "锁屏 \(minute) 分钟复测：\(Self.describe(verified ?? after)) → \(Self.describe(check.difference))。"
                    comparison = change
                    calibrationMessage = change
                    if abs(check.difference) > AcousticTiming.tolerance {
                        let adjusted = try await align(check, device: device, id: id, server: server, audio: audio)
                        verified = adjusted
                        calibrationMessage = change + "已再次补偿：\(Self.describe(adjusted))。"
                    }
                }
            } catch is CancellationError {
                calibrationMessage = verified == nil ? "测量已取消。" : "长播复测已取消，已验证的补偿已保留。"
            } catch {
                if let comparison {
                    calibrationMessage = comparison + "本轮未更新补偿：\(error.localizedDescription)"
                } else if let verified {
                    calibrationMessage = "已保存补偿（\(Self.describe(verified))）。长播复测未完成：\(error.localizedDescription)"
                } else {
                    calibrationMessage = error.localizedDescription
                }
            }
        }
    }

    private func rememberForeground(_ device: LiveDevice, server: CastServer, value: Double?) {
        server.rememberForegroundCorrection(device.device, value: value)
        if let key = foregroundProfileKey {
            var previous = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
            previous[device.device] = value
            UserDefaults.standard.set(previous, forKey: key)
        }
    }

    private func calibrateForeground(_ device: LiveDevice) {
        guard calibration == nil, running, monitor, let server, let audio else { return }
        guard masterVolume >= 12 else { calibrationMessage = "请先调高总音量，让两台扬声器都能听清。"; return }
        calibrating = true
        calibration = Task {
            var changed = false
            var saved = false
            defer {
                if changed && !saved { _ = server.setForegroundCorrection(id: device.id, value: device.route) }
                calibrating = false
                calibration = nil
                refreshLiveDevices()
            }
            do {
                calibrationMessage = "正在准备麦克风……"
                var permitted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    permitted = await AVCaptureDevice.requestAccess(for: .audio)
                }
                try Task.checkCancellation()
                guard permitted else { throw AudioFailure("请在「系统设置 → 隐私与安全性 → 麦克风」允许 LanCast。") }
                var correction = device.route ?? 0
                guard server.setForegroundCorrection(id: device.id, value: correction) else { throw Self.deviceLost }
                changed = true
                calibrationMessage = "正在测量 Windows Edge 前台出声。请保持网页可见。"
                let before = try await measureForeground(server, audio: audio, device: device.id)
                var residual = before
                for attempt in 0..<2 {
                    try Task.checkCancellation()
                    if abs(residual) > 4 { correction -= residual }
                    else if attempt > 0 { break }
                    guard (-150...150).contains(correction) else { throw AcousticError.outOfRange }
                    guard server.setForegroundCorrection(id: device.id, value: correction) else { throw Self.deviceLost }
                    calibrationMessage = "正在复测前台出声，确认两台是否对齐……"
                    residual = try await measureForeground(server, audio: audio, device: device.id)
                }
                try Task.checkCancellation()
                guard server.foregroundDevices.contains(where: { $0.id == device.id }) else { throw Self.deviceLost }
                guard server.foregroundStable(id: device.id) else { throw AudioFailure("试播时出现迟到或需要额外缓冲，已恢复原设置。") }
                guard abs(residual) <= 4 else { throw AudioFailure("前台仍相差约 \(Int(abs(residual).rounded())) ms，已恢复原设置。") }
                rememberForeground(device, server: server, value: correction)
                saved = true
                calibrationMessage = "前台实测：\(Self.describe(before)) → \(Self.describe(residual))。"
            } catch is CancellationError {
                calibrationMessage = "已取消前台测量。"
            } catch {
                calibrationMessage = error.localizedDescription
            }
        }
    }

    private func measureForeground(_ server: CastServer, audio: BroadcastAudio, device: String) async throws -> Double {
        let recording = ProbeRecording()
        try recording.start()
        defer { recording.stop() }
        let pattern = AcousticPattern(first: ceil((clockMS() + 900) / 10) * 10)
        guard audio.startProbe(pattern, foreground: device) else { throw AudioFailure("暂时无法安排前台测试音，请重试。") }
        defer { audio.endProbe() }
        let end = pattern.end + server.playbackDelay + 650
        try await Task.sleep(for: .milliseconds(max(0, end - clockMS())))
        return try await recording.difference()
    }

    private func align(_ before: (hold: Double, difference: Double), device: LiveDevice, id: UInt64,
                       server: CastServer, audio: BroadcastAudio) async throws -> Double {
        try Task.checkCancellation()
        let priorDelay = server.playbackDelay
        let priorRoute = server.live.devices.first(where: { $0.id == device.id })?.route
        var route = AcousticTiming.route(target: priorDelay, hold: before.hold, difference: before.difference)
        var saved = false
        defer {
            if !saved && self.server === server {
                if !server.setAlignment(id: id, route: priorRoute, delay: priorDelay) {
                    _ = server.setAlignment(id: 0, route: nil, delay: priorDelay)
                }
                playbackDelay = server.playbackDelay
            }
        }
        var residual = before.difference
        for attempt in 0..<2 {
            guard AcousticTiming.routeRange.contains(route) else { throw AcousticError.outOfRange }
            let target = AcousticTiming.target(atLeast: priorDelay, routes: [route])
            guard server.setAlignment(id: id, route: route, delay: target) else { throw Self.deviceLost }
            playbackDelay = target
            calibrationMessage = attempt == 0 ? "正在验证补偿。请保持锁屏和同一输出设备。" : "正在微调剩余偏差并复测……"
            let after = try await measure(server, audio: audio, id: id, lead: 690)
            try Task.checkCancellation()
            residual = after.difference
            if abs(residual) <= AcousticTiming.tolerance {
                guard server.live.devices.contains(where: { $0.id == device.id }) else { throw Self.deviceLost }
                server.rememberAcoustics(device.device, route: route)
                profiles[device.device] = route
                if let profileKey { UserDefaults.standard.set(profiles, forKey: profileKey) }
                saved = true
                return residual
            }
            route = AcousticTiming.route(target: target, hold: after.hold, difference: residual)
        }
        throw AudioFailure("补偿后仍相差约 \(Int(abs(residual).rounded())) ms，未保存。请靠近设备或改用内置扬声器再试。")
    }

    private static let deviceLost = AudioFailure("接收设备离开了广播或还没开始出声，请重新开始收听。")

    private static func describe(_ difference: Double) -> String {
        if abs(difference) < 3 { return "偏差小于 3 ms" }
        return "接收设备\(difference > 0 ? "晚" : "早")约 \(Int(abs(difference).rounded())) ms"
    }

    private func measure(_ server: CastServer, audio: BroadcastAudio, id: UInt64, lead: Double, quiet: Double = 160) async throws
        -> (hold: Double, difference: Double) {
        let recording = ProbeRecording()
        try recording.start()
        defer { recording.stop() }
        guard let hold = server.live.beginProbe(id: id) else { throw Self.deviceLost }
        defer { audio.endProbe(); server.live.endProbe(id: id) }
        let pattern = AcousticPattern(first: ceil((clockMS() + lead) / 10) * 10, quiet: quiet)
        guard audio.startProbe(pattern, id: id) else { throw AudioFailure("暂时无法安排测试音，请重新开始广播。") }
        let end = pattern.first + AcousticPattern.lastTone + server.playbackDelay + AcousticTiming.maxTarget + 220
        try await Task.sleep(for: .milliseconds(max(0, end - clockMS())))
        let difference = try await recording.difference()
        return (hold, difference)
    }

    func importLyrics() {
        guard let player = server?.player else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "选择当前歌曲的 LRC 或 TXT 歌词"
        panel.begin { [weak self, weak player] response in
            guard response == .OK, let self, let player, self.server?.player === player,
                  let url = panel.url, ["lrc", "txt"].contains(url.pathExtension.lowercased()),
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 128_000,
                  let data = try? Data(contentsOf: url), let lyrics = String(data: data, encoding: .utf8) else {
                if response == .OK { self?.message = "请选择 UTF-8 编码的 LRC 或 TXT 歌词。" }
                return
            }
            player.loadLyrics(lyrics) { [weak self] success in
                Task { @MainActor in self?.message = success ? "已加载当前曲目歌词。" : "请先在音乐 App 中选中曲目。" }
            }
        }
    }
}

private extension Int {
    var clampedVolume: Int { Swift.min(100, Swift.max(0, self)) }
}

struct BroadcastView: View {
    @ObservedObject var model: BroadcastModel
    @State private var selectedURL: URL?
    @State private var copied = false
    @State private var showLinkReset = false
    @State private var showCalibration = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("LanCast").font(.title2.weight(.semibold))
                Spacer()
                Label(model.running ? "广播中 · \(model.clients) 台收听设备" : "未广播",
                      systemImage: model.running ? "dot.radiowaves.left.and.right" : "dot.circle")
                    .foregroundStyle(model.running ? Color.green : Color.secondary)
            }
            Divider()
            TextField("广播名称", text: $model.roomName)
                .textFieldStyle(.roundedBorder).disabled(model.running)
            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("音源", selection: $model.tone) {
                        Text("系统声音").tag(false)
                        Text("测试音").tag(true)
                    }.pickerStyle(.segmented)
                    Toggle("Mac 扬声器同步播放", isOn: $model.monitor)
                    valueSlider("基础播放缓冲", value: $model.delay, range: 150...AcousticTiming.maxTarget, step: 10)
                    if model.monitor {
                        valueSlider("Mac 出声校准", value: $model.correction, range: -150...150, step: 1)
                    }
                }.disabled(model.running)
                VStack(spacing: 8) {
                    if let url = selectedURL ?? model.urls.first, let qr = qrImage(url) {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 130, height: 130)
                            .padding(7).background(.white).accessibilityLabel("加入广播二维码")
                        Button { copy(url) } label: {
                            Label(copied ? "已复制" : "复制接收链接", systemImage: "doc.on.doc")
                        }
                        Button {
                            guard var control = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
                            control.host = "127.0.0.1"
                            control.fragment = "control"
                            if let page = control.url { NSWorkspace.shared.open(page) }
                        } label: {
                            Label("打开控制网页", systemImage: "safari")
                        }
                        if model.urls.count > 1 {
                            Picker("接入方式", selection: $selectedURL) {
                                ForEach(model.urls, id: \.self) { url in
                                    Text(url.host?.hasSuffix(".local") == true ? "固定链接" : (url.host ?? "IPv4"))
                                        .tag(Optional(url))
                                }
                            }.labelsHidden()
                        }
                    } else {
                        Image(systemName: "qrcode").font(.system(size: 44)).foregroundStyle(.tertiary)
                            .frame(width: 144, height: 144)
                    }
                }.frame(width: 156)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("总音量", systemImage: model.masterVolume == 0 ? "speaker.slash" : "speaker.wave.2")
                    Spacer()
                    Text("\(model.masterVolume)%").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { Double(model.masterVolume) }, set: model.setMasterVolume), in: 0...100, step: 1)
                    .accessibilityLabel("总音量")
            }
            if model.running && model.monitor {
                HStack {
                    Button {
                        model.refreshLiveDevices()
                        showCalibration = true
                    } label: {
                        Label("实测出声", systemImage: "waveform.and.mic")
                    }
                    Spacer()
                    Text("共同缓冲 \(Int(model.playbackDelay)) ms")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if !model.tone {
                Divider()
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 9) {
                        Toggle("连接音乐 App", isOn: $model.connectMusic).disabled(model.running)
                        if model.connectMusic {
                            Toggle("允许接收端控制播放", isOn: $model.remoteControl).disabled(model.running)
                            Toggle("从 LRCLIB 查找歌词", isOn: $model.onlineLyrics)
                                .help("开启时向 LRCLIB 发送歌曲名、歌手、专辑和时长")
                        }
                    }
                    Spacer()
                    if model.running && model.connectMusic {
                        Button { model.importLyrics() } label: { Label("加载歌词", systemImage: "music.note.list") }
                    }
                }
            }
            if !model.networkMessage.isEmpty { Text(model.networkMessage).foregroundStyle(.orange) }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                Button { showLinkReset = true } label: {
                    Label("重置接收链接", systemImage: "link.badge.plus")
                }.disabled(model.running)
                Spacer()
                Button {
                    if model.running { model.stop() } else { model.start() }
                } label: {
                    Label(model.running ? "停止广播" : "开始广播", systemImage: model.running ? "stop.fill" : "play.fill")
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 532)
        .onChange(of: model.urls) { _, urls in
            if selectedURL.map({ urls.contains($0) }) != true { selectedURL = urls.first }
            copied = false
        }
        .confirmationDialog("重置后，旧接收链接与二维码将无法使用。", isPresented: $showLinkReset) {
            Button("重置链接", role: .destructive) { model.resetJoinLink() }
        }
        .sheet(isPresented: $showCalibration, onDismiss: model.cancelCalibration) {
            CalibrationView(model: model)
        }
    }

    private func valueSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) ms").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step).accessibilityLabel(title)
        }
    }

    private func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    private func qrImage(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 4, y: 4)),
              let bitmap = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: bitmap, size: image.extent.size)
    }
}

private struct CalibrationView: View {
    @ObservedObject var model: BroadcastModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: String?
    @State private var recheck = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("实测出声", systemImage: "waveform.and.mic").font(.headline)
            if model.liveDevices.isEmpty {
                Text("等待设备开始收听。支持 Windows Edge 网页前台和原有的后台收听设备。").foregroundStyle(.secondary)
            } else {
                Picker("接收设备", selection: $selected) {
                    ForEach(model.liveDevices) { device in
                        Text("\(device.label) · \(device.code)\(device.acoustic ? " · 有补偿" : "")")
                            .tag(Optional(device.id))
                    }
                }.disabled(model.calibrating)
            }
            let foreground = model.liveDevices.first(where: { $0.id == selected })?.foreground == true
            Text(foreground ? "两台都用扬声器，并让 Mac 麦克风能听清两台。保持 Edge 网页在前台。测试音会短暂代替音乐，录音不会保存或上传。" :
                 "把待测设备放到 Mac 旁，两台都用内置扬声器。保持手机或平板锁屏，测试音会短暂代替音乐。麦克风录音不会保存或上传。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !foreground { Toggle("锁屏后复测（1、5 分钟）", isOn: $recheck).disabled(model.calibrating) }
            if !model.calibrationMessage.isEmpty {
                Text(model.calibrationMessage).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.calibrating { ProgressView().controlSize(.small) }
                else if let device = model.liveDevices.first(where: { $0.id == selected && $0.acoustic }) {
                    Button("清除补偿") { model.clearCalibration(device) }
                }
                Spacer()
                Button(model.calibrating ? "取消测量" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("开始测量") {
                    if let device = model.liveDevices.first(where: { $0.id == selected }) { model.calibrate(device, recheck: recheck) }
                }.buttonStyle(.borderedProminent)
                    .disabled(model.calibrating || !model.liveDevices.contains { $0.id == selected && $0.ready })
            }
        }.padding(22).frame(width: 420)
            .task {
                while !Task.isCancelled {
                    model.refreshLiveDevices()
                    if !model.liveDevices.contains(where: { $0.id == selected }) { selected = model.liveDevices.first?.id }
                    try? await Task.sleep(for: .milliseconds(450))
                }
            }
    }
}

@main struct LanCastApp: App {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var model = BroadcastModel()

    init() {
        if CommandLine.arguments.contains("--self-test") {
            do {
                let args = CommandLine.arguments
                let music = args.contains("--demo-player") || args.contains("--music-player")
                    ? MusicPlayer(allowControls: args.contains("--demo-player"), onlineLyrics: args.contains("--online-lyrics"),
                                  demo: args.contains("--demo-player")) : nil
                let port = args.firstIndex(of: "--port").flatMap { args.dropFirst($0 + 1).first }.flatMap(UInt16.init)
                let server = try CastServer(player: music, port: port)
                music?.start()
                let tone = !CommandLine.arguments.contains("--system")
                let monitor = CommandLine.arguments.contains("--monitor")
                let audio = BroadcastAudio(server: server, localCorrection: 0, monitor: monitor)
                var reported = false
                try audio.start(tone: tone, onMonitorSignal: monitor ? {
                    DispatchQueue.main.async {
                        if !reported { fputs("Mac output mixer rendered audio\n", stderr); reported = true }
                    }
                } : nil, outputChanged: {})
                try server.start { port in
                    print("http://127.0.0.1:\(port)/\(server.token)/")
                    fflush(stdout)
                } onError: { error in
                    fputs("\(error.localizedDescription)\n", stderr)
                    exit(1)
                }
                let foregroundTest = args.contains("--foreground-calibration-test") ? Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
                    let devices = server.foregroundDevices
                    guard devices.count == 1, let device = devices.first,
                          server.setForegroundCorrection(id: device.id, value: -24) else { return }
                    timer.invalidate()
                    let pattern = AcousticPattern(first: ceil((clockMS() + 1300) / 10) * 10)
                    _ = audio.startProbe(pattern, foreground: device.id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                        audio.endProbe()
                        fputs(server.foregroundStable(id: device.id) ? "Foreground trial remained stable\n" : "Foreground trial was unstable\n", stderr)
                    }
                } : nil
                withExtendedLifetime((audio, server, foregroundTest)) { RunLoop.main.run() }
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
            exit(0)
        }
    }

    var body: some Scene {
        Window("LanCast", id: "broadcast") {
            BroadcastView(model: model)
        }.windowResizability(.contentSize)
        MenuBarExtra {
            Button("打开 LanCast") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "broadcast")
            }
            if model.running {
                Button("停止广播") { model.stop() }
            }
            Divider()
            Button("退出 LanCast") { model.stop(); NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            Label("LanCast", systemImage: model.running ? "dot.radiowaves.left.and.right" : "speaker.wave.2")
        }
    }
}
