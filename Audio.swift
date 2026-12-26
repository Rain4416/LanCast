import AVFoundation
import AppKit
import CoreAudio
import Foundation

func clockMS() -> Double {
    AVAudioTime.seconds(forHostTime: mach_absolute_time()) * 1000
}

struct AudioFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func check(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw AudioFailure("\(operation) (\(status))") }
}

func monitorOutputUID() -> String? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var device: AudioObjectID = 0
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
          device != 0 else { return nil }
    address.mSelector = kAudioDevicePropertyDeviceUID
    var uid: Unmanaged<CFString>?
    size = UInt32(MemoryLayout.size(ofValue: uid))
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr else { return nil }
    return uid.map { $0.takeRetainedValue() as String }
}

final class SystemTap {
    private var tap = AudioObjectID(0)
    private var aggregate = AudioObjectID(0)
    private var callback: AudioDeviceIOProcID?
    private var started = false

    func open() throws -> AudioStreamBasicDescription {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        func processObject(for pid: pid_t) -> AudioObjectID? {
            var pid = pid
            var object = AudioObjectID(0)
            var size = UInt32(MemoryLayout.size(ofValue: object))
            let result = AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout.size(ofValue: pid)),
                                                    &pid, &size, &object)
            return result == noErr && object != 0 ? object : nil
        }
        guard let own = processObject(for: getpid()) else { throw AudioFailure("Broadcaster audio process unavailable") }
        let siblingPIDs = Bundle.main.bundleIdentifier.map {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier)
        } ?? []
        let excluded = Set([own] + siblingPIDs.compactMap(processObject))
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Array(excluded))
        description.name = "LanCast System Audio"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap")

        address.mSelector = kAudioTapPropertyFormat
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Read tap audio format")
        guard format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
            throw AudioFailure("The current audio device does not provide stereo Float32 PCM")
        }
        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LanCast Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                              kAudioSubTapDriftCompensationKey: true]]
        ]
        try check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &aggregate), "Create capture device")
        return format
    }

    func start(on queue: DispatchQueue, receive: @escaping (Double, [Float]) -> Void) throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&callback, aggregate, queue) { _, input, time, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let left = buffers.first, let leftData = left.mData else { return }
            let timestamp = time.pointee
            let host = timestamp.mFlags.contains(.hostTimeValid) && timestamp.mHostTime != 0
                ? AVAudioTime.seconds(forHostTime: timestamp.mHostTime) * 1000 : clockMS()
            if left.mNumberChannels == 2 {
                let data = leftData.assumingMemoryBound(to: Float.self)
                let samples = Int(left.mDataByteSize) / 4
                if samples > 0 && samples % 2 == 0 {
                    receive(host, Array(UnsafeBufferPointer(start: data, count: samples)))
                }
            } else if buffers.count == 2, left.mNumberChannels == 1, buffers[1].mNumberChannels == 1,
                      let right = buffers[1].mData, buffers[1].mDataByteSize == left.mDataByteSize {
                let a = leftData.assumingMemoryBound(to: Float.self)
                let b = right.assumingMemoryBound(to: Float.self)
                let frames = Int(left.mDataByteSize) / 4
                guard frames > 0 else { return }
                var stereo = [Float](repeating: 0, count: frames * 2)
                for i in 0..<frames { stereo[i * 2] = a[i]; stereo[i * 2 + 1] = b[i] }
                receive(host, stereo)
            }
        }, "Register audio capture")
        try check(AudioDeviceStart(aggregate, callback), "Start system capture (check macOS audio recording permission)")
        started = true
    }

    func stop() {
        if let callback {
            if started { AudioDeviceStop(aggregate, callback) }
            AudioDeviceDestroyIOProcID(aggregate, callback)
            self.callback = nil
        }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        started = false
    }

    deinit { stop() }
}

final class BroadcastAudio {
    private let captureQueue = DispatchQueue(label: "lancast.capture", qos: .userInteractive)
    private let playbackQueue = DispatchQueue(label: "lancast.monitor", qos: .userInteractive)
    private var tap: SystemTap?
    private var timer: DispatchSourceTimer?
    private var probeTimer: DispatchSourceTimer?
    private var probeWindow: Range<Double>?
    private var foregroundProbe: (pattern: AcousticPattern, recipient: String)?
    private var encoder: LiveEncoder?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var nextLocalTime: Double?
    private var nextPacketTime: Double?
    private var currentGain: Float = 1
    private var configurationObserver: NSObjectProtocol?
    private let server: CastServer
    private let localCorrection: Double
    private let monitor: Bool

    init(server: CastServer, localCorrection: Double, monitor: Bool) {
        self.server = server
        self.localCorrection = localCorrection
        self.monitor = monitor
        currentGain = Float(server.masterVolume) / 100
    }

    func start(tone: Bool, onMonitorSignal: (() -> Void)? = nil, outputChanged: @escaping () -> Void) throws {
        let rate: Double
        if tone { rate = 48_000 } else {
            let source = SystemTap()
            tap = source
            rate = try source.open().mSampleRate
        }
        guard rate.isFinite, rate >= 8000, rate <= 192000,
              let audioFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw AudioFailure("Unsupported sample rate")
        }
        format = audioFormat
        encoder = try LiveEncoder(relay: server.live, format: audioFormat)
        if monitor {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: audioFormat)
            if let onMonitorSignal {
                engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in
                    if let first = buffer.floatChannelData?[0], (0..<Int(buffer.frameLength)).contains(where: { abs(first[$0]) > 0.05 }) {
                        onMonitorSignal()
                    }
                }
            }
            try engine.start()
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in outputChanged() }
        }
        if let tap {
            try tap.start(on: captureQueue) { [weak self] time, samples in self?.distribute(time, rate, samples) }
        } else {
            let source = DispatchSource.makeTimerSource(queue: captureQueue)
            var timestamp = clockMS() + 20
            var position = 0
            source.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(1))
            source.setEventHandler { [weak self] in
                while timestamp <= clockMS() + 4 {
                    var samples = [Float](repeating: 0, count: 1920)
                    for frame in 0..<960 {
                        let t = (position + frame) % 48_000
                        if t < 1440 {
                            let envelope = min(1, Double(t) / 144, Double(1440 - t) / 240)
                            let sample = Float(sin(2 * .pi * 880 * Double(t) / rate) * envelope * 0.22)
                            samples[frame * 2] = sample
                            samples[frame * 2 + 1] = sample
                        }
                    }
                    self?.distribute(timestamp, rate, samples)
                    position += 960
                    timestamp += 20
                    if timestamp < clockMS() - 100 { timestamp = clockMS(); break }
                }
            }
            timer = source
            source.resume()
        }
    }

    func startProbe(_ pattern: AcousticPattern, id: UInt64 = 0, foreground: String? = nil) -> Bool {
        captureQueue.sync {
            guard let rate = format?.sampleRate, probeWindow == nil, foregroundProbe == nil else { return false }
            if let foreground {
                foregroundProbe = (pattern, foreground)
                return true
            }
            probeWindow = pattern.start..<pattern.end
            let source = DispatchSource.makeTimerSource(queue: captureQueue)
            let wait = max(0, Int((pattern.start - clockMS()).rounded(.up)))
            var block = 0
            source.schedule(deadline: .now() + .milliseconds(wait), repeating: .milliseconds(20), leeway: .milliseconds(1))
            source.setEventHandler { [weak self] in
                guard let self else { return }
                while true {
                    let start = Int((Double(block) * rate / 50).rounded())
                    let timestamp = pattern.start + Double(start) * 1000 / rate
                    if timestamp >= pattern.end {
                        self.probeTimer?.cancel()
                        self.probeTimer = nil
                        return
                    }
                    guard timestamp <= clockMS() + 3 else { return }
                    block += 1
                    // Do not flood the output queue with backdated frames after a stalled callback.
                    guard timestamp > clockMS() - 100 else { continue }
                    let end = Int((Double(block) * rate / 50).rounded())
                    var remote: [Float] = []
                    var local: [Float] = []
                    remote.reserveCapacity((end - start)*2)
                    local.reserveCapacity((end - start)*2)
                    for frame in start..<end {
                        let elapsed = pattern.start - pattern.first + Double(frame) * 1000 / rate
                        let mac = AcousticPattern.sample(elapsed: elapsed, receiver: false)
                        let receiver = AcousticPattern.sample(elapsed: elapsed, receiver: true)
                        local.append(mac); local.append(mac)
                        remote.append(receiver); remote.append(receiver)
                    }
                    self.distribute(timestamp, rate, remote, probe: id, local: local)
                }
            }
            probeTimer = source
            source.resume()
            return true
        }
    }

    func endProbe() {
        captureQueue.sync {
            foregroundProbe = nil
            probeTimer?.cancel()
            probeTimer = nil
            probeWindow = nil
        }
    }

    private func distribute(_ captured: Double, _ rate: Double, _ samples: [Float], probe: UInt64 = 0, local: [Float]? = nil) {
        if local == nil && probeWindow?.contains(captured) == true { return }
        // A shared source timeline absorbs callback jitter without introducing packet gaps.
        let time = nextPacketTime.flatMap { abs($0 - captured) < 16 ? $0 : nil } ?? captured
        nextPacketTime = time + Double(samples.count / 2) * 1000 / rate
        let deadline = time + server.playbackDelay
        let gain = Float(server.masterVolume) / 100
        let ramp = max(1, min(Int(rate * 0.008), samples.count / 2))
        let previous = currentGain
        func scaled(_ pcm: [Float]) -> [Float] {
            if previous == 1 && gain == 1 { return pcm }
            return pcm.enumerated().map { index, sample in
                let weight = min(1, Float(index / 2 + 1) / Float(ramp))
                return sample * (previous + (gain - previous) * weight)
            }
        }
        currentGain = gain
        let output = scaled(samples)
        let normal = probe == 0 ? output : [Float](repeating: 0, count: samples.count)
        encoder?.append(output, at: time, probe: probe)
        var localOutput = local.map(scaled) ?? output
        if let (pattern, recipient) = foregroundProbe,
           time < pattern.end, time + Double(samples.count / 2) * 1000 / rate > pattern.start {
            // Insert test tones into the existing sample timeline without disturbing other streams.
            var remote = output
            for frame in 0..<(samples.count / 2) {
                let instant = time + Double(frame) * 1000 / rate
                guard instant >= pattern.start, instant < pattern.end else { continue }
                let elapsed = instant - pattern.first
                let mac = AcousticPattern.sample(elapsed: elapsed, receiver: false) * gain
                let receiver = AcousticPattern.sample(elapsed: elapsed, receiver: true) * gain
                localOutput[frame * 2] = mac; localOutput[frame * 2 + 1] = mac
                remote[frame * 2] = receiver; remote[frame * 2 + 1] = receiver
            }
            server.broadcast(normal, rate: rate, at: deadline, foreground: recipient, probe: remote)
        } else {
            server.broadcast(normal, rate: rate, at: deadline)
        }
        if monitor {
            let monitored = localOutput
            playbackQueue.async { [weak self] in self?.play(monitored, at: deadline) }
        }
    }

    private func play(_ samples: [Float], at time: Double) {
        guard let format, time > clockMS(),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count / 2)),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            channels[0][i] = samples[i * 2]; channels[1][i] = samples[i * 2 + 1]
        }
        let out = time - engine.outputNode.presentationLatency * 1000 + localCorrection
        let now = clockMS()
        let continuous = nextLocalTime.map { abs($0 - out) < 6 && $0 > now + 8 } ?? false
        if !continuous {
            player.stop()
            player.scheduleBuffer(buffer, at: nil)
            player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: max(now + 8, out) / 1000)))
        } else {
            player.scheduleBuffer(buffer)
        }
        nextLocalTime = (continuous ? nextLocalTime! : max(now + 8, out)) + Double(buffer.frameLength) * 1000 / format.sampleRate
    }

    func stop() {
        if let observer = configurationObserver { NotificationCenter.default.removeObserver(observer); configurationObserver = nil }
        tap?.stop()
        tap = nil
        timer?.cancel()
        timer = nil
        endProbe()
        encoder?.stop()
        encoder = nil
        playbackQueue.sync {
            if monitor { player.stop(); engine.stop() }
        }
    }
}

final class ProbeRecording: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var rate = 0.0
    private var limit = 0
    private var nextSample: AVAudioFramePosition?
    private var discontinuity = false
    private var installed = false

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        rate = format.sampleRate
        guard rate.isFinite, (8_000...192_000).contains(rate), format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved || format.channelCount == 1 else {
            throw AudioFailure("Mac 麦克风不可用。请在系统设置中检查声音输入。")
        }
        limit = Int(rate * 10)
        samples.reserveCapacity(limit)
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, time in
            guard let self, let data = buffer.floatChannelData?[0] else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            let count = min(Int(buffer.frameLength), self.limit - self.samples.count)
            guard count > 0 else { return }
            if time.isSampleTimeValid {
                if let next = self.nextSample, abs(time.sampleTime - next) > 8 { self.discontinuity = true }
                self.nextSample = time.sampleTime + Int64(buffer.frameLength)
            }
            self.samples.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
        }
        installed = true
        do { try engine.start() } catch {
            stop()
            throw AudioFailure("无法开启麦克风，请检查系统设置或切换回 Mac 内置输入。")
        }
    }

    func stop() {
        if installed {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
    }

    func difference() async throws -> Double {
        stop()
        let (pcm, dropped) = lock.withLock { (self.samples, self.discontinuity) }
        guard !dropped else { throw AcousticError.unstable }
        let sampleRate = rate
        return try await Task.detached(priority: .userInitiated) { try AcousticMeasure.difference(pcm, rate: sampleRate) }.value
    }

    deinit { stop() }
}
