import CryptoKit
import Foundation
import Network

final class CastServer {
    final class Peer {
        let connection: NWConnection
        var streaming = false
        var commandPending = false
        var joiningLive = false
        var pending = 0
        let foregroundID = UUID().uuidString
        var foregroundDevice: String?
        var foregroundCorrection: Double?
        var foregroundRevision = UUID().uuidString
        var foregroundUnstable = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    let queue = DispatchQueue(label: "lancast.network", qos: .userInitiated)
    let token: String
    let roomName: String
    private let hostPort: UInt16?
    private var listener: NWListener?
    private var countTimer: DispatchSourceTimer?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private let negotiation = DispatchQueue(label: "lancast.live-join", qos: .userInitiated, attributes: .concurrent)
    private let page: Data
    private let playerPage: Data
    private let livePage: Data
    private let cover: Data
    private let stateLock = NSLock()
    private var volume: Int
    private var delay: Double
    private var acousticRoutes: [String: Double]
    private var foregroundCorrections: [String: Double]
    let player: MusicPlayer?
    let live: LiveRelay
    private var lastCount = 0
    var onCount: (Int) -> Void = { _ in }
    var onVolume: (Int) -> Void = { _ in }

    static func newToken() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    init(player: MusicPlayer? = nil, volume: Int = 100, roomName: String = "LanCast", delay: Double = 250,
         token: String = CastServer.newToken(), port: UInt16? = nil, acousticRoutes: [String: Double] = [:],
         foregroundCorrections: [String: Double] = [:]) throws {
        self.player = player
        self.volume = min(100, max(0, volume))
        self.roomName = roomName
        self.token = token
        self.delay = delay
        self.acousticRoutes = acousticRoutes
        self.foregroundCorrections = foregroundCorrections
        hostPort = port
        guard let file = Bundle.main.url(forResource: "Receiver", withExtension: "html"),
              let script = Bundle.main.url(forResource: "ReceiverPlayer", withExtension: "js"),
              let liveScript = Bundle.main.url(forResource: "ReceiverLive", withExtension: "js"),
              let artwork = Bundle.main.url(forResource: "Cover", withExtension: "png") else {
            throw AudioFailure("Receiver page missing from the app bundle")
        }
        page = try Data(contentsOf: file)
        playerPage = try Data(contentsOf: script)
        livePage = try Data(contentsOf: liveScript)
        cover = try Data(contentsOf: artwork)
        live = try LiveRelay(delay: delay)
    }

    var masterVolume: Int {
        stateLock.withLock { volume }
    }

    var playbackDelay: Double { stateLock.withLock { delay } }

    func acousticRoute(_ device: String) -> Double? { stateLock.withLock { acousticRoutes[device] } }

    func rememberAcoustics(_ device: String, route: Double?) {
        stateLock.withLock { acousticRoutes[device] = route }
    }

    var foregroundDevices: [LiveDevice] {
        queue.sync {
            peers.values.compactMap { peer in
                guard peer.streaming, let device = peer.foregroundDevice else { return nil }
                return LiveDevice(id: peer.foregroundID, device: device, label: "Windows Edge · 前台", ready: true,
                                  acoustic: peer.foregroundCorrection != nil, route: peer.foregroundCorrection, foreground: true)
            }
        }
    }

    func setForegroundCorrection(id: String, value: Double?) -> Bool {
        queue.sync {
            guard let peer = peers.values.first(where: { $0.streaming && $0.foregroundID == id && $0.foregroundDevice != nil }) else { return false }
            peer.foregroundCorrection = value
            peer.foregroundRevision = UUID().uuidString
            peer.foregroundUnstable = false
            sendForegroundCorrection(peer)
            return true
        }
    }

    func foregroundStable(id: String) -> Bool {
        queue.sync { peers.values.contains { $0.streaming && $0.foregroundID == id && !$0.foregroundUnstable } }
    }

    func rememberForegroundCorrection(_ device: String, value: Double?) {
        queue.sync { foregroundCorrections[device] = value }
    }

    private func sendForegroundCorrection(_ peer: Peer) {
        let correction = peer.foregroundCorrection.map { String($0) } ?? "null"
        let data = Data("{\"correction\":\(correction),\"revision\":\"\(peer.foregroundRevision)\"}".utf8)
        var frame = Data([0x81, UInt8(data.count)])
        frame.append(data)
        let id = ObjectIdentifier(peer)
        peer.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.remove(id) }
        })
    }

    func setAlignment(id: UInt64, route: Double?, delay: Double) -> Bool {
        guard live.align(id: id, route: route, delay: delay) else { return false }
        stateLock.withLock { self.delay = delay }
        return true
    }

    func setMasterVolume(_ value: Int) {
        queue.async { [weak self] in self?.applyMasterVolume(value) }
    }

    private func applyMasterVolume(_ value: Int) {
        guard (0...100).contains(value) else { return }
        let changed = stateLock.withLock {
            let changed = volume != value
            volume = value
            return changed
        }
        if changed { onVolume(value) }
    }

    func start(onReady: @escaping (UInt16) -> Void, onError: @escaping (Error) -> Void) throws {
        try listen(port: hostPort.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any, onReady: onReady, onError: onError)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.updateCount() }
        countTimer = timer
        timer.resume()
    }

    private func listen(port: NWEndpoint.Port, onReady: @escaping (UInt16) -> Void, onError: @escaping (Error) -> Void) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let listener = try NWListener(using: parameters, on: port)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, self.listener === listener else { return }
            switch state {
            case .ready: if let port = listener?.port { onReady(port.rawValue) }
            case .failed(.posix(.EADDRINUSE)) where port != .any:
                listener?.cancel()
                do { try self.listen(port: .any, onReady: onReady, onError: onError) }
                catch { onError(error) }
            case .failed(let error): onError(error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        guard peers.count < 64, Self.isLocal(connection.endpoint) else { connection.cancel(); return }
        let peer = Peer(connection)
        let id = ObjectIdentifier(peer)
        peers[id] = peer
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.remove(id)
            default: break
            }
        }
        connection.start(queue: queue)
        receiveRequest(peer, Data())
        queue.asyncAfter(deadline: .now() + 4) { [weak self, weak peer] in
            if let peer, !peer.streaming, !peer.commandPending, !peer.joiningLive { self?.remove(id) }
        }
    }

    private func receiveRequest(_ peer: Peer, _ initial: Data) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak peer] bytes, _, complete, error in
            guard let self, let peer else { return }
            var request = initial
            if let bytes { request.append(bytes) }
            if request.count <= 8192, let end = request.range(of: Data("\r\n\r\n".utf8)) {
                self.route(peer, String(decoding: request[..<end.lowerBound], as: UTF8.self),
                           body: Data(request[end.upperBound...]))
            } else if complete || error != nil || request.count > 8192 {
                self.remove(ObjectIdentifier(peer))
            } else { self.receiveRequest(peer, request) }
        }
    }

    private func route(_ peer: Peer, _ request: String, body: Data) {
        let lines = request.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count == 3 else { reply(peer, status: "400 Bad Request"); return }
        let headers = lines.dropFirst().reduce(into: [String: String]()) { result, line in
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { result[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        let path = first[1]
        let commandPath = path == "/\(token)/command"
        let volumePath = path == "/\(token)/volume"
        let foregroundPath = path == "/\(token)/foreground/unstable"
        let livePrefix = "/\(token)/live/"
        let liveAction = path.hasPrefix(livePrefix) ? path.dropFirst(livePrefix.count) : ""
        let livePath = ["offer", "timing", "leave"].contains(liveAction)
        if first[0] == "POST", commandPath || volumePath || livePath || foregroundPath {
            guard (!commandPath || player?.allowControls == true), let host = headers["host"], headers["origin"] == "http://\(host)" else {
                reply(peer, status: "403 Forbidden"); return
            }
            let limit = liveAction == "offer" ? 12_288 : 512
            guard let size = headers["content-length"].flatMap(Int.init), (1...limit).contains(size),
                  headers["transfer-encoding"] == nil,
                  headers["content-type"] == "application/json" else { reply(peer, status: "400 Bad Request"); return }
            receiveBody(peer, size: size, body: body) { [weak self, weak peer] bytes in
                guard let self, let peer else { return }
                if volumePath {
                    guard let payload = try? JSONDecoder().decode(VolumeRequest.self, from: bytes), (0...100).contains(payload.value) else {
                        self.reply(peer, status: "400 Bad Request"); return
                    }
                    self.applyMasterVolume(payload.value)
                    self.reply(peer, status: "204 No Content")
                } else if foregroundPath {
                    guard let revision = try? JSONDecoder().decode(String.self, from: bytes),
                          let target = self.peers.values.first(where: { $0.streaming && $0.foregroundRevision == revision && $0.foregroundDevice != nil }) else {
                        self.reply(peer, status: "404 Not Found"); return
                    }
                    target.foregroundUnstable = true
                    self.reply(peer, status: "204 No Content")
                } else if livePath {
                    self.receiveLive(peer, action: liveAction, body: bytes)
                } else if let player = self.player { self.receiveCommand(peer, player, body: bytes) }
            }
            return
        }
        guard first[0] == "GET" else { reply(peer, status: "405 Method Not Allowed"); return }
        switch path {
        case "/\(token)/": reply(peer, type: "text/html; charset=utf-8", page)
        case "/\(token)/player.js": reply(peer, type: "text/javascript; charset=utf-8", playerPage)
        case "/\(token)/live.js": reply(peer, type: "text/javascript; charset=utf-8", livePage)
        case "/\(token)/cover.png": reply(peer, type: "image/png", cover)
        case "/\(token)/player":
            let state = player?.stateJSON(volume: masterVolume, roomName: roomName, delay: playbackDelay)
                ?? (try? JSONEncoder().encode(SessionState(masterVolume: masterVolume, roomName: roomName))) ?? Data("{}".utf8)
            reply(peer, type: "application/json", state)
        case "/\(token)/clock": reply(peer, type: "text/plain", Data(String(clockMS()).utf8))
        case _ where path == "/\(token)/stream" || path.hasPrefix("/\(token)/stream?foreground="):
            guard let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16,
                  headers["upgrade"]?.lowercased() == "websocket", headers["sec-websocket-version"] == "13" else {
                reply(peer, status: "400 Bad Request"); return
            }
            if path != "/\(token)/stream" {
                let device = String(path.dropFirst("/\(token)/stream?foreground=".count))
                guard Self.isDeviceID(device), let host = headers["host"], headers["origin"] == "http://\(host)" else {
                    reply(peer, status: "403 Forbidden"); return
                }
                peer.foregroundDevice = device
                peer.foregroundCorrection = foregroundCorrections[device]
            }
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
            peer.connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self, weak peer] error in
                guard let self, let peer else { return }
                if error != nil { self.remove(ObjectIdentifier(peer)); return }
                if peer.foregroundDevice != nil { self.sendForegroundCorrection(peer) }
                peer.streaming = true
                self.updateCount()
                // Receivers send no application data. Any inbound frame ends the session.
                peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak peer] _, _, _, _ in
                    if let peer { self?.remove(ObjectIdentifier(peer)) }
                }
            })
        default:
            if path.hasPrefix("/\(token)/art/"), let id = path.split(separator: "/").last,
               let artwork = player?.artwork(id: String(id)) {
                reply(peer, type: artwork.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", artwork)
            } else { reply(peer, status: "404 Not Found") }
        }
    }

    private struct VolumeRequest: Decodable { let value: Int }
    private struct LiveOffer: Decodable { let sdp: String; let device: String?; let label: String? }
    private struct LiveAnswer: Encodable { let id: String; let sdp: String }
    private struct LiveRequest: Decodable {
        let id: String
        let path: Double?
        let kind: Int?
        let correction: Int?
        let output: Double?
    }
    private struct SessionState: Encodable {
        let status = "disabled"
        let masterVolume: Int
        let roomName: String
    }

    private static func ipv4(_ endpoint: NWEndpoint) -> IPv4Address? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let value): return value
        case .ipv6(let value):
            if value.isLoopback { return IPv4Address.loopback }
            guard value.rawValue.prefix(12) == Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255]) else { return nil }
            return IPv4Address(Data(value.rawValue.suffix(4)))
        default: return nil
        }
    }

    private static func isLocal(_ endpoint: NWEndpoint) -> Bool {
        guard let address = ipv4(endpoint) else { return false }
        if address.isLoopback { return true }
        let remote = address.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return localInterfaces().contains { remote & $0.mask == $0.address & $0.mask }
    }

    static func isDeviceID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func receiveLive(_ peer: Peer, action: Substring, body: Data) {
        guard let remote = Self.ipv4(peer.connection.endpoint)?.debugDescription else {
            reply(peer, status: "403 Forbidden")
            return
        }
        if action == "offer" {
            guard let offer = try? JSONDecoder().decode(LiveOffer.self, from: body), !offer.sdp.utf8.contains(0),
                  offer.device.map(Self.isDeviceID) ?? true else {
                reply(peer, status: "400 Bad Request"); return
            }
            guard peers.values.filter({ $0.joiningLive }).count < 4 else {
                reply(peer, status: "429 Too Many Requests"); return
            }
            peer.joiningLive = true
            let id = ObjectIdentifier(peer)
            let device = offer.device ?? ""
            let label = offer.label.flatMap { ["iPhone", "iPad", "Android", "Windows", "Mac"].contains($0) ? $0 : nil } ?? "网页接收端"
            negotiation.async { [weak self] in
                guard let self else { return }
                let answer = self.live.offer(offer.sdp, remote: remote, device: device, label: label, route: self.acousticRoute(device))
                self.queue.async {
                    guard let peer = self.peers[id] else {
                        if let answer { self.live.remove(id: answer.id, remote: remote) }
                        return
                    }
                    if let answer, let json = try? JSONEncoder().encode(LiveAnswer(id: String(answer.id), sdp: answer.sdp)) {
                        self.reply(peer, type: "application/json", json)
                    } else { self.reply(peer, status: "422 Unprocessable Content") }
                }
            }
            return
        }
        guard let request = try? JSONDecoder().decode(LiveRequest.self, from: body), let id = UInt64(request.id), id != 0 else {
            reply(peer, status: "400 Bad Request"); return
        }
        if action == "leave" {
            live.remove(id: id, remote: remote)
            reply(peer, status: "204 No Content"); return
        }
        guard let kind = request.kind, (0...2).contains(kind), let correction = request.correction, (-150...150).contains(correction),
              request.path.map({ $0.isFinite && (0...900).contains($0) }) ?? (kind == 0),
              request.output.map({ $0.isFinite && (0...500).contains($0) }) ?? true else {
            reply(peer, status: "400 Bad Request"); return
        }
        if let report = live.timing(id: id, remote: remote, path: request.path, kind: kind,
                                    correction: correction, output: request.output) {
            reply(peer, type: "application/json", report)
        } else { reply(peer, status: "404 Not Found") }
    }

    private func receiveBody(_ peer: Peer, size: Int, body: Data, completion: @escaping (Data) -> Void) {
        if body.count < size {
            peer.connection.receive(minimumIncompleteLength: 1, maximumLength: size - body.count) { [weak self, weak peer] bytes, _, _, _ in
                guard let self, let peer, let bytes, !bytes.isEmpty else { return }
                self.receiveBody(peer, size: size, body: body + bytes, completion: completion)
            }
            return
        }
        guard body.count == size else { reply(peer, status: "400 Bad Request"); return }
        completion(body)
    }

    private func receiveCommand(_ peer: Peer, _ player: MusicPlayer, body: Data) {
        guard let command = try? JSONDecoder().decode(PlayerCommand.self, from: body), command.isValid else {
            reply(peer, status: "400 Bad Request"); return
        }
        guard peers.values.filter({ $0.commandPending }).count < 8 else {
            reply(peer, status: "429 Too Many Requests"); return
        }
        peer.commandPending = true
        let id = ObjectIdentifier(peer)
        queue.asyncAfter(deadline: .now() + 7) { [weak self, weak peer] in
            if let peer, peer.commandPending { self?.remove(id) }
        }
        player.perform(command) { [weak self, weak peer] success in
            guard let self, let peer else { return }
            self.queue.async { self.reply(peer, status: success ? "204 No Content" : "409 Conflict") }
        }
    }

    private func reply(_ peer: Peer, status: String = "200 OK", type: String = "text/plain", _ body: Data = Data()) {
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n\r\n".utf8)
        response.append(body)
        let id = ObjectIdentifier(peer)
        peer.connection.send(content: response, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.remove(id) })
    }

    func broadcast(_ samples: [Float], rate: Double, at time: Double, foreground: String? = nil, probe: [Float]? = nil) {
        queue.async { [weak self] in
            guard let self, self.peers.values.contains(where: { $0.streaming }) else { return }
            let length = 16 + samples.count * 4
            var frame = Data([0x82])
            if length < 126 {
                frame.append(UInt8(length))
            } else if length <= Int(UInt16.max) {
                frame.append(126)
                var size = UInt16(length).bigEndian
                withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            } else {
                frame.append(127)
                var size = UInt64(length).bigEndian
                withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            }
            var header = [time, rate]
            header.withUnsafeMutableBytes { frame.append(contentsOf: $0) }
            var probeFrame = frame
            if let probe { probe.withUnsafeBytes { probeFrame.append(contentsOf: $0) } }
            samples.withUnsafeBytes { frame.append(contentsOf: $0) }
            for peer in Array(self.peers.values) where peer.streaming {
                let id = ObjectIdentifier(peer)
                // Keep a brief socket scheduling burst from disconnecting every receiver.
                guard peer.pending < 128 else { self.remove(id); continue }
                peer.pending += 1
                let payload = probe != nil && peer.foregroundID == foreground ? probeFrame : frame
                peer.connection.send(content: payload, completion: .contentProcessed { [weak self, weak peer] error in
                    if error != nil { self?.remove(id) }
                    else if let peer { peer.pending -= 1 }
                })
            }
        }
    }

    private func remove(_ id: ObjectIdentifier) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.connection.stateUpdateHandler = nil
        peer.connection.cancel()
        if peer.streaming { updateCount() }
    }

    private func updateCount() {
        let count = live.count + peers.values.filter { $0.streaming }.count
        if count != lastCount { lastCount = count; onCount(count) }
    }

    func stop() {
        live.stop()
        queue.sync {
            countTimer?.cancel()
            countTimer = nil
            listener?.cancel()
            listener = nil
            for id in Array(peers.keys) { remove(id) }
        }
    }
}

private func localInterfaces() -> [(name: String, address: UInt32, mask: UInt32, text: String)] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var addresses: [(String, UInt32, UInt32, String)] = []
    var cursor = list
    while let current = cursor {
        let entry = current.pointee
        cursor = entry.ifa_next
        guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
              entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
        let name = String(cString: entry.ifa_name)
        guard name.hasPrefix("en") || name.hasPrefix("bridge"), let netmask = entry.ifa_netmask else { continue }
        let raw = UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_addr.s_addr
        let mask = UnsafeRawPointer(netmask).load(as: sockaddr_in.self).sin_addr.s_addr
        guard mask != 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            addresses.append((name, raw, mask, String(cString: host)))
        }
    }
    return addresses.sorted { $0.0 < $1.0 }
}

func localIPv4() -> [String] { localInterfaces().map(\.text) }
