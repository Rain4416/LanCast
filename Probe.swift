import Foundation

enum AcousticTiming {
    static let maxTarget = 1200.0
    static let routeRange = -200.0...1160.0
    static let tolerance = 8.0

    static func route(target: Double, hold: Double, difference: Double) -> Double {
        target - hold + difference
    }

    static func target(atLeast base: Double, routes: some Sequence<Double>) -> Double {
        let minimum = routes.map { ceil(($0 + 40) / 10) * 10 }.max() ?? 0
        return min(maxTarget, max(base, minimum))
    }
}

struct AcousticPattern {
    static let offsets = [0.0, 1370, 2860]
    static let frequencies = [[1070.0, 1430], [1810.0, 2330]]
    static let halfLength = 42.0
    static let lastTone = offsets[2] + halfLength * 2

    let first: Double
    var quiet: Double = 160
    var start: Double { first - quiet }
    var end: Double { first + Self.lastTone + quiet }

    static func sample(elapsed: Double, receiver: Bool) -> Float {
        guard let start = offsets.last(where: { $0 <= elapsed }) else { return 0 }
        let elapsed = elapsed - start
        guard elapsed < halfLength * 2 else { return 0 }
        let part = elapsed < halfLength ? 0 : 1
        let t = elapsed - Double(part) * halfLength
        let envelope = min(1, t / 4, (halfLength - t) / 4)
        let frequency = frequencies[receiver ? 1 : 0][part]
        return Float(0.22 * envelope * sin(2 * .pi * frequency * t / 1000))
    }
}

enum AcousticError: LocalizedError {
    case noMac, noReceiver, unstable, outOfRange

    var errorDescription: String? {
        switch self {
        case .noMac: return "没测到 Mac 的测试音。请检查扬声器音量，并让麦克风靠近两台设备。"
        case .noReceiver: return "没测到接收设备的测试音。请确认锁屏后仍在播、声音未静音，再测一次。"
        case .unstable: return "出声偏差不稳定，本次未保存。请靠近设备、减少环境声音后重试。"
        case .outOfRange: return "当前出声偏差超出可补偿范围，本次未保存。请先用内置扬声器测试。"
        }
    }
}

enum AcousticMeasure {
    static func difference(_ pcm: [Float], rate: Double) throws -> Double {
        guard rate.isFinite, (8_000...192_000).contains(rate) else { throw AcousticError.unstable }
        let span = Int(rate * 0.010)
        let hop = max(1, Int((rate * 0.002).rounded()))
        let minOnsetWindows = Int(ceil(0.015 * rate / Double(hop)))
        guard pcm.count > span else { throw AcousticError.noMac }
        let strideMS = Double(hop) * 1000 / rate
        let freqs = AcousticPattern.frequencies.flatMap { $0 }
        let bins = freqs.flatMap { [$0, $0 - 155, $0 + 155] }
        let coefficients = bins.map { 2 * cos(2 * .pi * $0 / rate) }
        let weights = (0..<span).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(span)) }
        var energies = Array(repeating: [Double](), count: 4)
        for start in stride(from: 0, through: pcm.count - span, by: hop) {
            var powers = [Double](repeating: 0, count: bins.count)
            for (bin, coefficient) in coefficients.enumerated() {
                var old = 0.0
                var older = 0.0
                for i in 0..<span {
                    let v = Double(pcm[start + i]) * weights[i] + coefficient * old - older
                    older = old
                    old = v
                }
                powers[bin] = max(0, old*old + older*older - coefficient*old*older)
            }
            for f in 0..<4 {
                let center = f * 3
                let power = powers[center]
                // Compare nearby frequencies, not full-band power: two speakers can be very unequal in level.
                energies[f].append(power > 2.4 * max(powers[center + 1], powers[center + 2]) ? power / Double(span * span) : 0)
            }
        }

        func onsets(_ index: Int) -> [Double] {
            let energy = energies[index]
            let paired = energies[index ^ 1]
            let threshold = max(2.5e-9, (energy.max() ?? 0) * 0.04)
            var list: [Double] = []
            var head: Int?
            for i in 0...energy.count {
                if i < energy.count && energy[i] >= threshold && energy[i] > paired[i] * 1.4 {
                    if head == nil { head = i }
                } else if let first = head {
                    if i - first >= minOnsetWindows { list.append(Double(first) * strideMS) }
                    head = nil
                }
            }
            return list
        }

        func signature(_ index: Int) -> [Double]? {
            let second = onsets(index + 1)
            let half = AcousticPattern.halfLength
            let hits = onsets(index).filter { a in second.contains { abs($0 - a - half) <= 13 } }
            let offsets = AcousticPattern.offsets
            let matches: [[Double]] = hits.compactMap { head in
                let trail = offsets.dropFirst().compactMap { expected -> Double? in
                    let candidates = hits.filter { abs(($0 - head) - expected) <= 23 }
                    return candidates.min { abs($0 - head - expected) < abs($1 - head - expected) }
                }
                return trail.count == offsets.count - 1 ? [head] + trail : nil
            }
            guard let first = matches.first, matches.dropFirst().allSatisfy({ $0[0] - first[0] < 85 }) else { return nil }
            return first
        }

        guard let mac = signature(0) else { throw AcousticError.noMac }
        guard let receiver = signature(2) else { throw AcousticError.noReceiver }
        let changes = zip(mac, receiver).map { $1 - $0 }.sorted()
        guard changes[2] - changes[0] <= 21 else { throw AcousticError.unstable }
        guard abs(changes[1]) <= AcousticTiming.maxTarget else { throw AcousticError.outOfRange }
        return changes[1]
    }
}
