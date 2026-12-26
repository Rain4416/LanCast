import AVFoundation
import Foundation

struct ReceiverLink {
    let player: URL
    let clock: URL
    let stream: URL

    init?(_ text: String) {
        guard var url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "http", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 1, parts[0].utf8.count == 64,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        // WebKit lowercases DNS names before the navigation delegate sees the URL.
        url.host = host.lowercased()
        url.path = "/\(parts[0])/"
        url.fragment = "control"
        guard let player = url.url else { return nil }
        self.player = player
        url.fragment = nil
        url.path = "/\(parts[0])/clock"
        guard let clock = url.url else { return nil }
        self.clock = clock
        url.scheme = "ws"
        url.path = "/\(parts[0])/stream"
        guard let stream = url.url else { return nil }
        self.stream = stream
    }
}

enum ReceiverFailure: LocalizedError {
    case clock, output

    var errorDescription: String? {
        switch self {
        case .clock: return "无法读取 Mac 的播放时间。请确认已开播且设备在同一网络。"
        case .output: return "当前扬声器无法开始播放。"
        }
    }
}

func localSeconds() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

@MainActor final class Receiver {
    private let session: URLSession
    private let timeline = AudioTimeline()
    private var engine: AVAudioEngine?

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    func setTrim(_ milliseconds: Double) { timeline.update(trim: milliseconds / 1_000) }

    func listen(_ link: ReceiverLink, play: Bool = true, onReady: () -> Void = {}, onReconnecting: () -> Void = {},
                verify: ((Data) -> Void)? = nil, muteOutput: Bool = false,
                received: (@Sendable () -> Void)? = nil,
                checkOutput: (@Sendable () -> Void)? = nil,
                checkGaps: (@Sendable (AudioTimeline.RenderGaps) -> Void)? = nil) async throws {
        timeline.reset()
        defer { stop() }
        let offset = try await calibrate(link.clock, count: 9)
        try Task.checkCancellation()
        timeline.update(offset: offset)
        if play { try startAudio(muteOutput: muteOutput, checkOutput: checkOutput, checkGaps: checkGaps) }
        let calibration = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                if let offset = try? await self.calibrate(link.clock, count: 7), !Task.isCancelled {
                    self.timeline.update(offset: offset)
                }
            }
        }
        defer { calibration.cancel() }

        let retryDelays: [Duration] = [.milliseconds(150), .milliseconds(400), .seconds(1), .seconds(2)]
        var receivedAudio = false
        var retry = 0
        while !Task.isCancelled {
            do {
                try await Self.receiveStream(session, link.stream, timeline: timeline, onReady: {
                    receivedAudio = true
                    retry = 0
                    onReady()
                }, received: received, verify: verify)
            } catch {
                try Task.checkCancellation()
                guard receivedAudio, retry < retryDelays.count else { throw error }
                if retry == 0 { onReconnecting() }
                let wait = retryDelays[retry]
                retry += 1
                try await Task.sleep(for: wait)
            }
        }
    }

    // Keep steady-state packet delivery independent of scene transitions on the main actor.
    nonisolated private static func receiveStream(_ session: URLSession, _ url: URL, timeline: AudioTimeline,
                                                 onReady: @MainActor () -> Void,
                                                 received: (@Sendable () -> Void)?,
                                                 verify: (@MainActor (Data) -> Void)?) async throws {
        var ready = false
        var request = URLRequest(url: url)
        request.networkServiceType = .responsiveAV
        let socket = session.webSocketTask(with: request)
        socket.priority = URLSessionTask.highPriority
        socket.maximumMessageSize = 200_000
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        socket.resume()
        try await withTaskCancellationHandler {
            while !Task.isCancelled {
                guard case .data(let packet) = try await socket.receive() else { continue }
                guard !Task.isCancelled, timeline.insert(packet, receivedAt: localSeconds()) else { continue }
                received?()
                if !ready {
                    ready = true
                    await onReady()
                }
                if let verify { await verify(packet) }
            }
        } onCancel: {
            socket.cancel(with: .normalClosure, reason: nil)
        }
    }

    func renderForCheck(at time: Double, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        timeline.render(at: time, outputRate: 48_000, left: left, right: right, count: count, output: .init())
    }

    private func stop() {
        if let engine {
            engine.stop()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
        engine = nil
    }

    private func calibrate(_ clock: URL, count: Int) async throws -> Double {
        var samples: [ClockSample] = []
        for _ in 0..<count {
            let sent = localSeconds()
            let (data, response) = try await session.data(from: clock)
            let received = localSeconds()
            if (response as? HTTPURLResponse)?.statusCode == 200,
               let text = String(data: data, encoding: .utf8), let server = Double(text) {
                samples.append(ClockSample(sent: sent, received: received, server: server / 1_000))
            }
        }
        guard let result = ClockSample.offset(samples) else { throw ReceiverFailure.clock }
        return result
    }

    private func startAudio(muteOutput: Bool, checkOutput: (@Sendable () -> Void)?,
                            checkGaps: (@Sendable (AudioTimeline.RenderGaps) -> Void)?) throws {
        #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .default)
        try audio.setPreferredIOBufferDuration(0.020)
        try audio.setActive(true)
        #endif
        let engine = AVAudioEngine()
        self.engine = engine
        let rate = engine.outputNode.inputFormat(forBus: 0).sampleRate
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { throw ReceiverFailure.output }
        let timeline = self.timeline
        let outputState = AudioTimeline.Output()
        let latency = engine.outputNode.presentationLatency
        let source = AVAudioSourceNode(format: format) { _, timestamp, count, buffers in
            let output = UnsafeMutableAudioBufferListPointer(buffers)
            guard output.count == 2, let left = output[0].mData, let right = output[1].mData else { return kAudio_ParamError }
            let stamp = timestamp.pointee
            let time = stamp.mFlags.contains(.hostTimeValid) ? AVAudioTime.seconds(forHostTime: stamp.mHostTime) + latency : .nan
            let sampleTime = stamp.mFlags.contains(.sampleTimeValid) ? stamp.mSampleTime : .nan
            let gaps = timeline.render(at: time, outputRate: rate, left: left.assumingMemoryBound(to: Float.self),
                                       right: right.assumingMemoryBound(to: Float.self), count: Int(count),
                                       output: outputState, sampleTime: sampleTime)
            checkGaps?(gaps)
            return noErr
        }
        engine.attach(source)
        if let checkOutput {
            let measurement = AVAudioMixerNode()
            engine.attach(measurement)
            engine.connect(source, to: measurement, format: format)
            engine.connect(measurement, to: engine.mainMixerNode, format: format)
            measurement.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in
                if let channel = buffer.floatChannelData?[0],
                   (0..<Int(buffer.frameLength)).contains(where: { abs(channel[$0]) > 0.01 }) { checkOutput() }
            }
        } else {
            engine.connect(source, to: engine.mainMixerNode, format: format)
        }
        if muteOutput { engine.mainMixerNode.outputVolume = 0 }
        engine.prepare()
        try engine.start()
    }
}
