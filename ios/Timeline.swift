import Foundation

struct ClockSample {
    let sent: Double
    let received: Double
    let server: Double

    static func offset(_ samples: [Self]) -> Double? {
        let best = samples.filter { $0.server.isFinite && $0.received >= $0.sent }
            .sorted { ($0.received - $0.sent) < ($1.received - $1.sent) }.prefix(3)
        let offsets = best.map { $0.server - ($0.sent + $0.received) * 0.5 }.sorted()
        return offsets.isEmpty ? nil : offsets[offsets.count / 2]
    }
}

final class AudioTimeline: @unchecked Sendable {
    struct RenderGaps {
        var missing = 0
        var busy = 0
    }

    // Each render consumer owns its fade state, including when it cannot acquire the packet lock.
    final class Output: @unchecked Sendable {
        private var last = SIMD2<Float>.zero
        private var fadeFrom = SIMD2<Float>.zero
        private var remaining = 0
        private var missing = false
        private var lastTimestamp: (host: Double, frame: Double)?

        func playbackTime(hostTime: Double, sampleTime: Double, rate: Double) -> Double {
            if hostTime.isFinite {
                lastTimestamp = sampleTime.isFinite ? (hostTime, sampleTime) : nil
                return hostTime
            }
            if let lastTimestamp {
                let elapsed = (sampleTime - lastTimestamp.frame) / rate
                if elapsed > 0 && elapsed <= 0.1 { return lastTimestamp.host + elapsed }
            }
            lastTimestamp = nil
            return .nan
        }

        @inline(__always) func apply(_ sample: SIMD2<Float>?, fadeFrames: Int) -> SIMD2<Float> {
            if missing != (sample == nil) {
                missing = sample == nil
                fadeFrom = last
                remaining = fadeFrames
            }
            let target = sample ?? .zero
            if remaining > 0 {
                remaining -= 1
                let weight = Float(remaining) / Float(fadeFrames)
                last = fadeFrom * weight + target * (1 - weight)
            } else {
                last = target
            }
            return last
        }
    }

    private let lock = NSLock()
    private let capacity = 1 << 19
    private var tags: [Int64]
    private var samples: [SIMD2<Float>]
    private var rate = 0.0
    private var wantedOffset = 0.0
    private var currentOffset: Double?
    private var anchor: Double?
    private var endFrame: Int64?
    private var trim = 0.0

    init() {
        tags = Array(repeating: .min, count: capacity)
        samples = Array(repeating: .zero, count: capacity)
    }

    func update(offset: Double) {
        if offset.isFinite { lock.withLock { wantedOffset = offset } }
    }

    func update(trim: Double) {
        if trim.isFinite { lock.withLock { self.trim = max(-0.2, min(0.2, trim)) } }
    }

    func reset() {
        lock.withLock {
            tags = Array(repeating: .min, count: capacity)
            currentOffset = nil
            anchor = nil
            endFrame = nil
        }
    }

    @discardableResult
    func insert(_ packet: Data, receivedAt: Double) -> Bool {
        let count = (packet.count - 16) / 8
        guard packet.count >= 24, (packet.count - 16) % 8 == 0, count <= 24_000 else { return false }
        return packet.withUnsafeBytes { raw in
            func value(_ index: Int) -> Double {
                Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: index, as: UInt64.self)))
            }
            let deadline = value(0) / 1_000
            let packetRate = value(8)
            guard deadline.isFinite, (0...1e10).contains(deadline), (8_000...192_000).contains(packetRate) else { return false }
            let decoded = (0..<count).map { i -> SIMD2<Float> in
                let a = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 16 + i * 8, as: UInt32.self)))
                let b = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 20 + i * 8, as: UInt32.self)))
                return SIMD2(a.isFinite ? a : 0, b.isFinite ? b : 0)
            }
            return lock.withLock {
                let serverNow = receivedAt + wantedOffset
                guard deadline + Double(count) / packetRate > serverNow, deadline < serverNow + 1.5 else { return false }
                // Tag samples by absolute frame so holes and wrapped storage cannot replay stale audio.
                let start = Int64((deadline * packetRate).rounded())
                if rate != packetRate {
                    tags = Array(repeating: .min, count: capacity)
                    anchor = nil
                    endFrame = nil
                    rate = packetRate
                }
                if anchor == nil { anchor = deadline - Double(start) / rate }
                let predicted = Int64(((deadline - anchor!) * rate).rounded())
                let frame = endFrame.flatMap { abs($0 - predicted) <= 1 ? $0 : nil } ?? predicted
                let slot = Int(truncatingIfNeeded: frame) & (capacity - 1)
                let contiguous = min(count, capacity - slot)
                // Copy in at most two spans to keep the render thread's lock uncontended.
                decoded.withUnsafeBufferPointer { source in
                    samples.withUnsafeMutableBufferPointer { destination in
                        let input = source.baseAddress!
                        let output = destination.baseAddress!
                        output.advanced(by: slot).update(from: input, count: contiguous)
                        if contiguous < count {
                            output.update(from: input.advanced(by: contiguous), count: count - contiguous)
                        }
                    }
                }
                tags.withUnsafeMutableBufferPointer { tags in
                    for i in 0..<contiguous { tags[slot + i] = frame + Int64(i) }
                    for i in contiguous..<count { tags[i - contiguous] = frame + Int64(i) }
                }
                endFrame = max(frame + Int64(count), endFrame ?? .min)
                return true
            }
        }
    }

    @discardableResult
    func render(at hardwareTime: Double, outputRate: Double, left outL: UnsafeMutablePointer<Float>,
                right outR: UnsafeMutablePointer<Float>, count: Int, output: Output, sampleTime: Double = .nan) -> RenderGaps {
        guard count > 0, (8_000...192_000).contains(outputRate) else { return .init() }
        let fadeFrames = Int((outputRate * 0.002).rounded())
        let playbackTime = output.playbackTime(hostTime: hardwareTime, sampleTime: sampleTime, rate: outputRate)
        func fillGap() {
            for i in 0..<count {
                let sample = output.apply(nil, fadeFrames: fadeFrames)
                outL[i] = sample.x
                outR[i] = sample.y
            }
        }
        guard lock.try() else { fillGap(); return .init(busy: count) }
        defer { lock.unlock() }
        guard let anchor, playbackTime.isFinite else { fillGap(); return .init(missing: count) }
        let effective = currentOffset ?? wantedOffset
        let duration = Double(count) / outputRate
        let change = min(duration * 0.003, max(-duration * 0.003, wantedOffset - effective))
        currentOffset = effective + change
        let first = (playbackTime + effective - trim - anchor) * rate
        guard abs(first) < 1e16 else { fillGap(); return .init(missing: count) }
        let step = rate / outputRate * (1 + change / duration)
        var missing = 0
        for i in 0..<count {
            let position = first + Double(i) * step
            let floor = position.rounded(.down)
            let frame = Int64(floor)
            let slot = Int(truncatingIfNeeded: frame) & (capacity - 1)
            let next = (slot + 1) & (capacity - 1)
            var sample: SIMD2<Float>?
            if tags[slot] == frame {
                let first = samples[slot]
                if tags[next] == frame + 1 {
                    let mix = Float(position - floor)
                    sample = first * (1 - mix) + samples[next] * mix
                } else {
                    sample = first
                }
            } else { missing += 1 }
            let smoothed = output.apply(sample, fadeFrames: fadeFrames)
            outL[i] = smoothed.x
            outR[i] = smoothed.y
        }
        return .init(missing: missing)
    }
}
