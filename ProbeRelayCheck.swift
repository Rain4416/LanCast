import Foundation

@main struct ProbeRelayCheck {
    static func main() throws {
        let server = try CastServer()
        let audio = BroadcastAudio(server: server, localCorrection: 0, monitor: false)
        try audio.start(tone: true, outputChanged: {})
        try server.start { port in
            print("http://127.0.0.1:\(port)/\(server.token)/")
            fflush(stdout)
        } onError: { _ in exit(1) }
        DispatchQueue.global(qos: .utility).async {
            while let line = readLine(), !line.isEmpty {
                guard let device = server.live.devices.first(where: { $0.device == line }), let id = UInt64(device.id),
                      let lag = server.live.beginProbe(id: id) else { exit(2) }
                let pattern = AcousticPattern(first: ceil((clockMS() + 250) / 10) * 10)
                guard audio.startProbe(pattern, id: id) else { exit(3) }
                print("probe-started"); fflush(stdout)
                Thread.sleep(forTimeInterval: (pattern.end + lag + 350 - clockMS()) / 1000)
                audio.endProbe()
                server.live.endProbe(id: id)
                let route = 320.0
                let delay = AcousticTiming.target(atLeast: server.playbackDelay, routes: [route])
                guard server.setAlignment(id: id, route: route, delay: delay) else { exit(4) }
                server.rememberAcoustics(device.device, route: route)
                print("aligned"); fflush(stdout)
            }
        }
        withExtendedLifetime((server, audio)) { RunLoop.main.run() }
    }
}
