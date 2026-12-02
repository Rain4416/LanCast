import Foundation

@main struct ProbeCheck {
    private static func test(_ name: String, _ test: () throws -> Bool) throws {
        guard try test() else { print("FAIL: \(name)"); exit(1) }
        print("OK: \(name)")
    }

    private static func recording(rate: Double, shift: Double, micGain: Float = 0.38,
                                  mac: Bool = true, receiver: Bool = true, wander: Bool = false) -> [Float] {
        var rng: UInt32 = 0x2c7f0acf
        return (0..<Int(rate * 5.2)).map { i in
            let time = Double(i) * 1000 / rate
            let macAt = time - 1080
            let varied = wander && macAt > 1320 && macAt < 1850 ? 52.0 : 0.0
            let remoteAt = macAt - shift - varied
            rng = rng &* 1_664_525 &+ 1_013_904_223
            let noise = (Float(rng >> 8) / 16_777_216 - 0.5) * 0.003
            let background = Float(0.008 * sin(2 * .pi * 341 * time / 1000)) + noise
            let macWave = mac ? AcousticPattern.sample(elapsed: macAt, receiver: false) : 0
            let remoteWave = receiver ? AcousticPattern.sample(elapsed: remoteAt, receiver: true) : 0
            return macWave * 0.7 + remoteWave * micGain + background
        }
    }

    static func main() throws {
        try test("speaker onsets share a clock at 44.1 kHz and 48 kHz") {
            for rate in [44_100.0, 48_000.0] {
                for shift in [-735.0, -43, 0, 7, 245, 870] {
                    let result = try AcousticMeasure.difference(recording(rate: rate, shift: shift, micGain: 0.09), rate: rate)
                    guard abs(shift - result) <= 6 else { print("\(shift) measured as \(result)"); return false }
                }
            }
            return true
        }
        try test("one missing or unstable output cannot look aligned") {
            var failed = 0
            for (mac, receiver, wander) in [(false, true, false), (true, false, false), (true, true, true)] {
                do {
                    _ = try AcousticMeasure.difference(recording(rate: 48_000, shift: 56, mac: mac, receiver: receiver, wander: wander),
                                                       rate: 48_000)
                } catch { failed += 1 }
            }
            return failed == 3
        }
        try test("delay increases only when the receiver cannot send earlier") {
            let likelyPath = AcousticTiming.route(target: 250, hold: 200, difference: 270)
            return likelyPath == 320 && AcousticTiming.target(atLeast: 250, routes: [likelyPath, 30]) == 360 &&
                AcousticTiming.target(atLeast: 250, routes: [-40, 90]) == 250
        }
    }
}
