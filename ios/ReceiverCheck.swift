import Foundation

enum CheckError: Error {
    case condition(String)
}

private final class RenderCheck: @unchecked Sendable {
    private let signal = DispatchSemaphore(value: 0)
    func foundTone() { signal.signal() }
    var passed: Bool { signal.wait(timeout: .now()) == .success }
}

@main struct ReceiverCheck {
    @MainActor static func main() async throws {
        try testRoomLink()
        try testTimeline()
        try testShortGap()
        try testSharedBuffer()
        try testMissingHostTimestamp()
        if CommandLine.arguments.count > 1 {
            guard let room = readLine(), let link = ReceiverLink(room) else { throw CheckError.condition("Missing room URL") }
            try await testTransition(link)
            try await testStream(link, play: CommandLine.arguments.contains("--play"))
        }
    }

    @MainActor static func testTransition(_ link: ReceiverLink) async throws {
        let receiver = Receiver()
        let packets = DispatchSemaphore(value: 0)
        let task = Task {
            try await receiver.listen(link, play: false, received: { packets.signal() })
        }
        try await Task.sleep(for: .seconds(1))
        while packets.wait(timeout: .now()) == .success {}
        let end = DispatchTime.now() + .milliseconds(600)
        var count = 0
        while packets.wait(timeout: end) == .success { count += 1 }
        task.cancel()
        _ = await task.result
        guard count >= 20 else { throw CheckError.condition("Stream stalled during UI transition") }
        print("Packets accepted during 600 ms main actor stall:", count)
    }

    static func testRoomLink() throws {
        let room = String(repeating: "a", count: 64)
        let path = "/\(room)/"
        guard let named = ReceiverLink("http://Mac-2.local:51942" + path),
              named.player.absoluteString == "http://mac-2.local:51942" + path + "#control",
              named.clock.absoluteString == "http://mac-2.local:51942" + path + "clock",
              named.stream.absoluteString == "ws://mac-2.local:51942" + path + "stream",
              let numeric = ReceiverLink("http://192.168.0.2:51942" + path),
              numeric.player.absoluteString == "http://192.168.0.2:51942" + path + "#control" else {
            throw CheckError.condition("Room link must match the URL WebKit uses")
        }
    }

    static func packet(at deadline: Double, rate: Double = 48_000, count: Int = 960) -> Data {
        var packet = Data()
        for value in [deadline * 1_000, rate] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { packet.append(contentsOf: $0) }
        }
        for frame in 0..<count {
            let valueAtFrame = Float(frame) / 1_000 + 0.01
            for value in [valueAtFrame, -valueAtFrame] {
                withUnsafeBytes(of: value.bitPattern.littleEndian) { packet.append(contentsOf: $0) }
            }
        }
        return packet
    }

    static func testTimeline() throws {
        let timeline = AudioTimeline()
        timeline.update(offset: 1_000)
        let checkClock = ClockSample.offset([
            .init(sent: 10, received: 10.002, server: 1_010.001),
            .init(sent: 11, received: 11.004, server: 1_011.002),
            .init(sent: 12, received: 12.003, server: 1_012.0015),
            .init(sent: 13, received: 13.8, server: 1_013.001),
        ])
        guard let checkClock, abs(checkClock - 1_000) < 1e-9 else { throw CheckError.condition("Clock filter") }
        let start = 20.25
        var left = [Float](repeating: 0, count: 240)
        var right = left
        var output = AudioTimeline.Output()
        func render(_ time: Double) {
            left.withUnsafeMutableBufferPointer { a in
                right.withUnsafeMutableBufferPointer { b in
                    _ = timeline.render(at: time, outputRate: 48_000, left: a.baseAddress!, right: b.baseAddress!, count: a.count, output: output)
                }
            }
        }
        var worstError = 0.0
        for skew in [-0.0001, 0.0001] {
            timeline.reset()
            output = AudioTimeline.Output()
            for second in 0...300 {
                let cursor = start + Double(second)
                if second.isMultiple(of: 5) { timeline.update(offset: 1_000 + Double(second) * skew) }
                for block in 0..<24 {
                    let local = cursor + Double(block) / 50
                    let drift = (local - start) * skew
                    guard timeline.insert(packet(at: local + 1_000), receivedAt: local - 0.25 - drift) else {
                        throw CheckError.condition("Expected stream packet")
                    }
                    for position in [0.004, 0.009] {
                        render(local + position - drift)
                        for index in left.indices {
                            let expectedFrame = position * 48_000 + Double(index)
                            let renderedFrame = (Double(left[index]) - 0.01) * 1_000
                            let error = abs(expectedFrame - renderedFrame) * 1_000 / 48_000
                            guard left[index] > 0, left[index] == -right[index], error < 0.6 else {
                                throw CheckError.condition("Signal or sample position lost after clock correction")
                            }
                            worstError = max(worstError, error)
                        }
                    }
                }
            }
        }
        render(322)
        render(322.005)
        guard left.allSatisfy({ $0 == 0 }), right.allSatisfy({ $0 == 0 }),
              !timeline.insert(packet(at: 1_321), receivedAt: 322),
              !timeline.insert(Data([1, 2, 3]), receivedAt: 322) else { throw CheckError.condition("Gap or late handling") }
        print("Five simulated minutes at +/-100 ppm drift: max sample position error \(String(format: "%.3f", worstError)) ms; expired and missing samples rejected.")
    }

    static func testShortGap() throws {
        let timeline = AudioTimeline()
        let start = 20.25
        let rate = 48_000.0
        // Leave a 5 ms hole between two high-amplitude audio ramps.
        let high = packet(at: start, count: 960)
        let resume = packet(at: start + 0.025, count: 960)
        guard timeline.insert(high, receivedAt: start - 0.25),
              timeline.insert(resume, receivedAt: start - 0.245) else {
            throw CheckError.condition("Unable to buffer the gap fixture")
        }
        var left = [Float](repeating: 0, count: 240)
        var right = left
        let output = AudioTimeline.Output()
        var last: Float = 0
        var biggestStep: Float = 0
        for block in 0..<8 {
            left.withUnsafeMutableBufferPointer { a in
                right.withUnsafeMutableBufferPointer { b in
                    _ = timeline.render(at: start + (Double(block * 240) + 0.25) / rate, outputRate: rate,
                                        left: a.baseAddress!, right: b.baseAddress!, count: a.count, output: output)
                }
            }
            for (index, sample) in left.enumerated() {
                biggestStep = max(biggestStep, abs(sample - last))
                guard sample == -right[index] else { throw CheckError.condition("Channel balance during gap") }
                last = sample
            }
            if block == 4 || block == 5 {
                let lastFadeFrame = Int(rate * 0.002) - 1
                let expected: Float = block == 4 ? 0 : (Float(lastFadeFrame) + 0.25) / 1_000 + 0.01
                guard abs(left[lastFadeFrame] - expected) < 0.00001 else {
                    throw CheckError.condition("Fade must finish in 2 ms without shifting the timeline")
                }
            }
        }
        print("Largest sample jump around a missing packet: \(biggestStep)")
        guard biggestStep < 0.03 else { throw CheckError.condition("Audible discontinuity across a missing packet") }
    }

    static func testSharedBuffer() throws {
        for delay in [250, 1100] {
            let timeline = AudioTimeline()
            let output = AudioTimeline.Output()
            var left = [Float](repeating: 0, count: 480)
            var right = left
            var missing = 0
            var sent = 0
            for now in stride(from: 0, to: 5000, by: 10) {
                if !(1500..<2400).contains(now) {
                    while sent <= now {
                        timeline.insert(packet(at: Double(sent + delay) / 1000, count: 480), receivedAt: Double(now) / 1000)
                        sent += 10
                    }
                }
                if now < delay { continue }
                let gaps = left.withUnsafeMutableBufferPointer { a in
                    right.withUnsafeMutableBufferPointer { b in
                        timeline.render(at: Double(now) / 1000 + 0.25 / 48000, outputRate: 48000,
                                        left: a.baseAddress!, right: b.baseAddress!, count: a.count, output: output)
                    }
                }
                missing += gaps.missing
            }
            print("Shared buffer", delay, "ms, 900 ms delivery stall, missing ms:", missing / 48)
            guard missing == (delay == 250 ? 650 * 48 : 0) else { throw CheckError.condition("Shared buffer") }
        }
    }

    static func testMissingHostTimestamp() throws {
        let timeline = AudioTimeline()
        let output = AudioTimeline.Output()
        let start = 50.25
        let rate = 48_000.0
        guard timeline.insert(packet(at: start), receivedAt: start - 0.25) else {
            throw CheckError.condition("Timestamp fixture was not accepted")
        }
        var left = [Float](repeating: 0, count: 240)
        var right = left
        func render(hostTime: Double, frame: Double) -> AudioTimeline.RenderGaps {
            left.withUnsafeMutableBufferPointer { a in
                right.withUnsafeMutableBufferPointer { b in
                    timeline.render(at: hostTime, outputRate: rate, left: a.baseAddress!, right: b.baseAddress!,
                                    count: a.count, output: output, sampleTime: frame)
                }
            }
        }
        _ = render(hostTime: start + 0.25 / rate, frame: 12_000)
        let gaps = render(hostTime: .nan, frame: 12_240)
        guard gaps.missing == 0, abs(left[100] - 0.35025) < 0.0001 else {
            throw CheckError.condition("Audio dropped even though only the host timestamp was missing")
        }
        let stale = render(hostTime: .nan, frame: 48_000)
        _ = render(hostTime: start + 0.25 / rate, frame: 12_000)
        let reset = render(hostTime: .nan, frame: 9_000)
        guard stale.missing == 240, reset.missing == 240 else {
            throw CheckError.condition("A stale timestamp anchor must not be reused")
        }
        print("Short host timestamp gaps preserve scheduled audio")
    }

    @MainActor static func testStream(_ link: ReceiverLink, play: Bool) async throws {
        let receiver = Receiver()
        var packets = 0
        var toneDeadline: Double?
        let rendered = RenderCheck()
        let checkOutput: @Sendable () -> Void = { rendered.foundTone() }
        let task = Task {
            try await receiver.listen(link, play: play, verify: { packet in
                packets += 1
                if toneDeadline == nil && packet.count >= 16 + 21 * 8 {
                    packet.withUnsafeBytes { raw in
                        let deadline = Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self))) / 1_000
                        let sample = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 20 * 8 + 16, as: UInt32.self)))
                        if abs(sample) > 0.01 { toneDeadline = deadline }
                    }
                }
            }, muteOutput: true, checkOutput: play ? checkOutput : nil)
        }
        try await Task.sleep(for: .seconds(7))
        var left = [Float](repeating: 0, count: 240)
        var right = left
        if let toneDeadline {
            left.withUnsafeMutableBufferPointer { a in
                right.withUnsafeMutableBufferPointer { b in
                    receiver.renderForCheck(at: toneDeadline + 0.004, left: a.baseAddress!, right: b.baseAddress!, count: a.count)
                }
            }
        }
        task.cancel()
        let result = await task.result
        guard packets >= 100 else {
            if case .failure(let error) = result { throw CheckError.condition("Stream stalled at \(packets) packets: \(error)") }
            throw CheckError.condition("Expected at least 100 accepted packets, got \(packets)")
        }
        guard left.contains(where: { abs($0) > 0.01 }) else { throw CheckError.condition("Tone did not render on the host timeline") }
        print("Mac loopback passed: \(packets) packets accepted, server test tone rendered at its timestamp.")
        if play {
            guard rendered.passed else {
                throw CheckError.condition("The Mac audio engine did not render the test tone")
            }
            print("The muted Mac audio engine rendered the streamed test tone.")
        }
    }
}
