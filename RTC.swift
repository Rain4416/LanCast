import AVFoundation
import Foundation

struct LiveDevice: Decodable, Identifiable, Equatable {
    let id: String
    let device: String
    let label: String
    let ready: Bool
    let acoustic: Bool
    let route: Double?
    let foreground: Bool?
    var code: String { String(device.suffix(6)).uppercased() }
}

final class LiveRelay {
    private let handle: UInt64

    init(delay: Double) throws {
        handle = LanRTCStart(UInt32(delay.rounded()))
        if handle == 0 { throw AudioFailure("Could not open the live audio port") }
    }

    deinit { stop() }
    func stop() { LanRTCStop(handle) }

    func write(_ bytes: UnsafeRawPointer, count: Int, at time: Double, probe: UInt64) {
        LanRTCWrite(handle, bytes.assumingMemoryBound(to: UInt8.self), Int32(count), time, probe)
    }

    func offer(_ sdp: String, remote: String, device: String, label: String, route: Double?) -> (id: UInt64, sdp: String)? {
        var answer: UnsafeMutablePointer<CChar>?
        let id = LanRTCOffer(handle, sdp, remote, device, label, route ?? .nan, &answer)
        guard id != 0, let answer else { return nil }
        defer { free(answer) }
        return (id, String(cString: answer))
    }

    func timing(id: UInt64, remote: String, path: Double?, kind: Int, correction: Int, output: Double?) -> Data? {
        guard let report = LanRTCTiming(handle, id, remote, path ?? .nan, Int32(kind), Int32(correction), output ?? .nan) else { return nil }
        defer { free(report) }
        return Data(bytes: report, count: strlen(report))
    }

    var devices: [LiveDevice] {
        guard let list = LanRTCDevices(handle) else { return [] }
        defer { free(list) }
        let data = Data(bytes: list, count: strlen(list))
        return (try? JSONDecoder().decode([LiveDevice].self, from: data)) ?? []
    }

    func beginProbe(id: UInt64) -> Double? {
        let lag = LanRTCProbeStart(handle, id)
        return lag >= 0 ? Double(lag) : nil
    }
    func endProbe(id: UInt64) { LanRTCProbeEnd(handle, id) }

    func align(id: UInt64, route: Double?, delay: Double) -> Bool {
        LanRTCAlign(handle, id, route ?? .nan, Int32(delay.rounded())) == 1
    }

    func remove(id: UInt64, remote: String) { LanRTCRemove(handle, id, remote) }
    var count: Int { Int(LanRTCCount(handle)) }
}

final class LiveEncoder {
    // Match the relay slot width so compensation can shift by one full Opus frame.
    private static let packetsPerSecond = 200.0
    private let queue = DispatchQueue(label: "lancast.opus", qos: .userInitiated)
    private let lock = NSLock()
    private let relay: LiveRelay
    private let converter: AVAudioConverter
    private let pcm: AVAudioPCMBuffer
    private let opus: AVAudioCompressedBuffer
    private let rate: Double
    private let lookahead: Double
    private var pending = 0
    private var fill = 0
    private var phase = 0.0
    private var frameSize = 0
    private var packetTime = 0.0
    private var expectedTime: Double?
    private var probeID: UInt64 = 0

    init(relay: LiveRelay, format: AVAudioFormat) throws {
        self.relay = relay
        rate = format.sampleRate
        let framesPerPacket = UInt32(48_000 / Self.packetsPerSecond)
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        guard let compressed = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: format, to: compressed), converter.maximumOutputPacketSize > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(ceil(rate / Self.packetsPerSecond))) else {
            throw AudioFailure("Could not create the live Opus encoder")
        }
        converter.primeMethod = .none
        converter.bitRate = 160_000
        self.converter = converter
        self.pcm = pcm
        opus = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: converter.maximumOutputPacketSize)
        lookahead = Double(converter.primeInfo.leadingFrames) / 48
    }

    func append(_ samples: [Float], at time: Double, probe: UInt64 = 0) {
        lock.lock()
        // Never drop a shared capture frame because the encoder briefly falls behind.
        // A short queue absorbs macOS scheduling bursts without creating a gap for every receiver.
        guard pending < 128 else { lock.unlock(); return }
        pending += 1
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.encode(samples, at: time, probe: probe)
            self.lock.lock(); self.pending -= 1; self.lock.unlock()
        }
    }

    private func encode(_ samples: [Float], at time: Double, probe: UInt64) {
        guard let channels = pcm.floatChannelData else { return }
        let frames = samples.count / 2
        // Capture callbacks can arrive with small timestamp jitter. The capture
        // timeline is already normalized by BroadcastAudio, so resetting the
        // Opus converter here would discard the partially filled frame and
        // create a shared audible gap on every receiver.
        if probe != probeID {
            converter.reset()
            fill = 0; phase = 0
        }
        probeID = probe
        expectedTime = time + Double(frames) * 1000 / rate
        for i in 0..<frames {
            if fill == 0 {
                let exact = rate / Self.packetsPerSecond + phase
                frameSize = Int(exact.rounded(.down))
                phase = exact - Double(frameSize)
                packetTime = time + Double(i) * 1000 / rate
            }
            channels[0][fill] = samples[i * 2]
            channels[1][fill] = samples[i * 2 + 1]
            fill += 1
            if fill == frameSize {
                sendPacket()
                fill = 0
            }
        }
    }

    private func sendPacket() {
        pcm.frameLength = AVAudioFrameCount(frameSize)
        opus.packetCount = 0
        opus.byteLength = 0
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: opus, error: &error) { [pcm] _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return pcm
        }
        if result != .error && opus.packetCount == 1 && opus.byteLength > 0 {
            relay.write(opus.data, count: Int(opus.byteLength), at: packetTime - lookahead, probe: probeID)
        }
    }

    func stop() { queue.sync {} }
}
