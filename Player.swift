import Foundation
import AppKit

struct PlayerState: Codable {
    var status: String = "disabled"
    var id: String? = nil
    var title: String? = nil
    var artist: String? = nil
    var album: String? = nil
    var duration: Double? = nil
    var position: Double? = nil
    var playing: Bool? = nil
    var shuffled: Bool? = nil
    var repeatMode: String? = nil
    var favorite: Bool? = nil
    var time: Double? = nil
    var delay: Double? = nil
    var art: String? = nil
    var lyrics: String? = nil
    var lyricsSource: String? = nil
    var lyricsPending: Bool? = nil
    var lyricsLookupFailed: Bool? = nil
    var onlineLyrics: Bool? = nil
    var masterVolume: Int? = nil
    var roomName: String? = nil
    var controls: Bool = false

    enum CodingKeys: String, CodingKey {
        case status, id, title, artist, album, duration, position, playing, shuffled, repeatMode, favorite
        case time, delay, art, lyrics, lyricsSource, lyricsPending, lyricsLookupFailed, onlineLyrics, masterVolume, roomName, controls
    }

    init(status: String = "disabled") { self.status = status }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        artist = try c.decodeIfPresent(String.self, forKey: .artist)
        album = try c.decodeIfPresent(String.self, forKey: .album)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        position = try c.decodeIfPresent(Double.self, forKey: .position)
        playing = try c.decodeIfPresent(Bool.self, forKey: .playing)
        shuffled = try c.decodeIfPresent(Bool.self, forKey: .shuffled)
        repeatMode = try c.decodeIfPresent(String.self, forKey: .repeatMode)
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite)
        controls = try c.decodeIfPresent(Bool.self, forKey: .controls) ?? false
    }

    var trackKey: String? {
        guard let title, !title.isEmpty else { return nil }
        return [id ?? "", title, artist ?? "", album ?? ""].joined(separator: "\u{001f}")
    }
}

struct PlayerCommand: Decodable {
    var action: String
    var value: Double?

    var isValid: Bool {
        if action == "seek" { return value.map { $0.isFinite && (0...86_400).contains($0) } ?? false }
        return value == nil && ["play", "pause", "previous", "next", "shuffle", "repeat", "favorite"].contains(action)
    }
}

final class MusicPlayer {
    private let worker = DispatchQueue(label: "lancast.music", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var cached = PlayerState()
    private var stopped = false
    private var cover: Data?
    private var trackKey: String?
    private var manualLyrics = [String: String]()
    private var resolvedLyrics: String?
    private var lyricsSource: String?
    private var lyricsPending = false
    private var lyricsLookupFailed = false
    private var lookupTask: URLSessionDataTask?
    private var lookupID: UUID?
    private var artID: String?
    private var onlineLyrics: Bool
    let allowControls: Bool
    private let demo: Bool
    private var demoTrack = 0
    private var demoPlaying = true
    private var demoPosition = 6.0
    private var demoClock = clockMS()
    private var demoShuffle = false
    private var demoRepeat = "off"
    private var demoFavorite = false

    init(allowControls: Bool, onlineLyrics: Bool, demo: Bool = false) {
        self.allowControls = allowControls
        self.onlineLyrics = onlineLyrics
        self.demo = demo
    }

    func start() {
        let pulse = DispatchSource.makeTimerSource(queue: worker)
        pulse.schedule(deadline: .now(), repeating: .milliseconds(650), leeway: .milliseconds(70))
        pulse.setEventHandler { [weak self] in self?.refresh() }
        timer = pulse
        pulse.resume()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        timer?.cancel()
        timer = nil
        worker.async { [weak self] in self?.lookupTask?.cancel() }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stateJSON(volume: Int, roomName: String, delay: Double) -> Data {
        lock.lock()
        var state = cached
        lock.unlock()
        state.masterVolume = volume
        state.roomName = roomName
        state.delay = delay
        return (try? JSONEncoder().encode(state)) ?? Data("{}".utf8)
    }

    func artwork(id: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return cached.art == id ? cover : nil
    }

    func setOnlineLyrics(_ enabled: Bool) {
        worker.async { [weak self] in
            guard let self, !self.isStopped, self.onlineLyrics != enabled else { return }
            self.onlineLyrics = enabled
            self.lookupTask?.cancel()
            self.lookupID = nil
            self.lyricsPending = false
            self.lyricsLookupFailed = false
            self.lock.lock()
            let state = self.cached
            self.lock.unlock()
            if enabled, let key = state.trackKey, self.manualLyrics[key] == nil, !Self.hasTiming(self.resolvedLyrics) {
                self.fetchLyrics(for: state, key: key)
            }
            self.updateCachedLyrics()
        }
    }

    func loadLyrics(_ body: String, completion: @escaping (Bool) -> Void) {
        worker.async { [weak self] in
            guard let self, !self.isStopped, let key = self.trackKey, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  body.utf8.count <= 128_000 else { completion(false); return }
            self.manualLyrics[key] = body
            self.resolvedLyrics = body
            self.lyricsSource = "local"
            self.lyricsPending = false
            self.lyricsLookupFailed = false
            self.lookupTask?.cancel()
            self.lookupID = nil
            self.updateCachedLyrics()
            completion(true)
        }
    }

    func perform(_ command: PlayerCommand, completion: @escaping (Bool) -> Void) {
        worker.async { [weak self] in
            guard let self, !self.isStopped, self.allowControls, command.isValid else {
                completion(false); return
            }
            if self.demo { self.runDemo(command); self.refresh(); completion(true); return }
            guard let script = Bundle.main.url(forResource: "Music", withExtension: "js") else { completion(false); return }
            _ = self.readMusic(script, command: command, acknowledged: completion)
        }
    }

    private func refresh() {
        guard !isStopped else { return }
        if demo {
            let now = clockMS()
            if demoPlaying { demoPosition = min(215, demoPosition + (now - demoClock) / 1000) }
            demoClock = now
            var state = PlayerState(status: "ready")
            state.title = demoTrack == 0 ? "Room Tone" : "Afterglow"
            state.artist = "LanCast"
            state.album = "Soundcheck"
            state.duration = 215
            state.position = demoPosition
            state.playing = demoPlaying
            state.shuffled = demoShuffle
            state.repeatMode = demoRepeat
            state.favorite = demoFavorite
            if trackKey != state.trackKey {
                trackKey = state.trackKey
                artID = "demo-\(demoTrack)"
                resolvedLyrics = demoTrack == 0 ? "[00:00]Room Tone\n[00:04]One sound, across the room\n[00:11]A little closer now\n[00:18]The evening fills with sound" : "[00:00]Afterglow\n[00:04]Every echo finds its place\n[00:12]<00:12>Let the <00:13>room <00:14>go quiet"
                lyricsSource = "demo"
            }
            let art = Bundle.main.url(forResource: "Cover", withExtension: "png").flatMap { try? Data(contentsOf: $0) }
            publish(state, at: now, artwork: art)
        } else if let script = Bundle.main.url(forResource: "Music", withExtension: "js") {
            _ = readMusic(script)
        }
    }

    private func readMusic(_ script: URL, command: PlayerCommand? = nil, acknowledged: ((Bool) -> Void)? = nil) -> Bool {
        let start = clockMS()
        var args = ["-l", "JavaScript", script.path, command?.action ?? "state"]
        if let value = command?.value { args.append(String(value)) }
        let result = runScript(args)
        guard let data = result.data, let state = try? JSONDecoder().decode(PlayerState.self, from: data) else {
            publish(PlayerState(status: result.error == -1743 ? "permission" : "unavailable"), at: start)
            acknowledged?(false)
            return false
        }
        let now = start + (clockMS() - start) / 2
        guard let key = state.trackKey else {
            lookupTask?.cancel()
            lookupID = nil
            lyricsLookupFailed = false
            trackKey = nil; artID = nil; resolvedLyrics = nil; lyricsSource = nil; lyricsPending = false
            publish(state, at: now)
            acknowledged?(false)
            return false
        }
        if key == trackKey {
            publish(state, at: now)
            acknowledged?(true)
            return true
        }
        lookupTask?.cancel()
        lookupID = nil
        lyricsLookupFailed = false
        trackKey = key
        artID = nil
        resolvedLyrics = manualLyrics[key]
        lyricsSource = resolvedLyrics == nil ? nil : "local"
        lyricsPending = true
        publish(state, at: now)
        acknowledged?(true)
        let details = runScript(["-l", "JavaScript", script.path, "details"]).data
        if resolvedLyrics == nil, let details,
           let payload = try? JSONDecoder().decode(PlayerStateDetails.self, from: details),
           payload.title == state.title, payload.id == state.id,
           let lyrics = payload.lyrics, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedLyrics = String(lyrics.prefix(30_000))
            lyricsSource = "music"
        }
        let art = readArtwork(state)
        if art != nil { artID = UUID().uuidString.lowercased() }
        lyricsPending = false
        if onlineLyrics && manualLyrics[key] == nil && !Self.hasTiming(resolvedLyrics) {
            fetchLyrics(for: state, key: key)
        }
        publish(state, at: now, artwork: art)
        return true
    }

    private func publish(_ state: PlayerState, at time: Double, artwork: Data? = nil) {
        var snapshot = state
        snapshot.time = time
        snapshot.controls = allowControls && state.status == "ready"
        snapshot.art = state.status == "ready" ? artID : nil
        snapshot.lyrics = state.status == "ready" ? resolvedLyrics : nil
        snapshot.lyricsSource = state.status == "ready" ? lyricsSource : nil
        snapshot.lyricsPending = state.status == "ready" && lyricsPending
        snapshot.lyricsLookupFailed = state.status == "ready" && lyricsLookupFailed
        snapshot.onlineLyrics = onlineLyrics
        lock.lock()
        if snapshot.art != cached.art { cover = artwork }
        cached = snapshot
        lock.unlock()
    }

    private func updateCachedLyrics() {
        lock.lock()
        cached.lyrics = resolvedLyrics
        cached.lyricsSource = lyricsSource
        cached.lyricsPending = lyricsPending
        cached.lyricsLookupFailed = lyricsLookupFailed
        cached.onlineLyrics = onlineLyrics
        lock.unlock()
    }

    private func readArtwork(_ state: PlayerState) -> Data? {
        // osascript can save state back into a compiled .scpt, invalidating the app signature.
        guard let script = Bundle.main.url(forResource: "Artwork", withExtension: "applescript") else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lancast-\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: file) }
        _ = runScript(["-l", "AppleScript", script.path, file.path, state.id ?? "", state.title ?? ""])
        guard let data = try? Data(contentsOf: file), data.count <= 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceThumbnailMaxPixelSize: 720, kCGImageSourceCreateThumbnailFromImageAlways: true
              ] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.86])
    }

    private func fetchLyrics(for state: PlayerState, key: String) {
        guard let title = state.title, let artist = state.artist, !artist.isEmpty,
              let duration = state.duration, duration > 0, duration < 86_400 else { return }
        let song = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
        var exact = URLComponents(string: "https://lrclib.net/api/get-cached")!
        exact.queryItems = song + [URLQueryItem(name: "album_name", value: state.album ?? ""),
                                    URLQueryItem(name: "duration", value: String(Int(duration.rounded())))]
        var search = URLComponents(string: "https://lrclib.net/api/search")!
        search.queryItems = song
        var albumSearch = URLComponents(string: "https://lrclib.net/api/search")!
        albumSearch.queryItems = [URLQueryItem(name: "q", value: [title, artist, state.album ?? ""].joined(separator: " "))]
        let endpoints = [exact.url, state.album?.isEmpty == false ? albumSearch.url : nil, search.url]
        let id = UUID()
        lookupID = id
        lyricsPending = true
        lookupLyrics(endpoints.compactMap { $0 }, for: state, key: key, id: id)
    }

    private func lookupLyrics(_ urls: [URL], for state: PlayerState, key: String, id: UUID) {
        guard let url = urls.first else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        request.setValue("LanCast/\(version) (optional lyrics lookup)", forHTTPHeaderField: "User-Agent")
        lookupTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.worker.async {
                guard !self.isStopped, self.trackKey == key, self.lookupID == id else { return }
                let status = (response as? HTTPURLResponse)?.statusCode
                if let data, data.count <= 2_000_000, status == 200 {
                    let decoder = JSONDecoder()
                    let matches = url.path == "/api/search" ? (try? decoder.decode([LRCMatch].self, from: data)) ?? [] :
                        (try? decoder.decode(LRCMatch.self, from: data)).map { [$0] } ?? []
                    let eligible = matches.filter { $0.matches(state) }
                    let album = Self.normalized(state.album)
                    let timed = eligible.filter { Self.hasTiming($0.syncedLyrics) }
                    let albumTimed = timed.filter { !album.isEmpty && Self.normalized($0.albumName) == album }
                    let candidates = albumTimed.isEmpty ? timed : albumTimed
                    let distinctLyrics = Set(candidates.compactMap(\.syncedLyrics))
                    if distinctLyrics.count == 1, let value = distinctLyrics.first {
                        self.resolvedLyrics = value; self.lyricsSource = "lrclib"
                    } else if self.resolvedLyrics == nil, let plain = eligible.first?.plainLyrics, !plain.isEmpty {
                        self.resolvedLyrics = plain; self.lyricsSource = "lrclib"
                    }
                }
                if !Self.hasTiming(self.resolvedLyrics), urls.count > 1 {
                    self.lookupLyrics(Array(urls.dropFirst()), for: state, key: key, id: id)
                    return
                }
                self.lyricsPending = false
                self.lyricsLookupFailed = error != nil || (status != 200 && status != 404)
                self.updateCachedLyrics()
            }
        }
        lookupTask?.resume()
    }

    private static func hasTiming(_ lyrics: String?) -> Bool {
        lyrics?.range(of: #"\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\]"#, options: .regularExpression) != nil
    }

    private static func normalized(_ input: String?) -> String {
        guard let input else { return "" }
        let unified = input.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? input
        return unified.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private func runDemo(_ command: PlayerCommand) {
        switch command.action {
        case "play": demoClock = clockMS(); demoPlaying = true
        case "pause": demoPlaying = false
        case "next", "previous": demoTrack = 1 - demoTrack; demoPosition = 0; demoClock = clockMS()
        case "seek": demoPosition = min(command.value ?? 0, 215); demoClock = clockMS()
        case "shuffle": demoShuffle.toggle()
        case "repeat": demoRepeat = demoRepeat == "off" ? "all" : demoRepeat == "all" ? "one" : "off"
        case "favorite": demoFavorite.toggle()
        default: break
        }
    }

    private struct PlayerStateDetails: Decodable { let id: String?; let title: String?; let lyrics: String? }
    private struct LRCMatch: Decodable {
        let duration: Double
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let syncedLyrics: String?
        let plainLyrics: String?

        func matches(_ state: PlayerState) -> Bool {
            abs(duration - (state.duration ?? 0)) <= 2 && MusicPlayer.normalized(trackName) == MusicPlayer.normalized(state.title) &&
                MusicPlayer.normalized(artistName) == MusicPlayer.normalized(state.artist)
        }
    }
}

private func runScript(_ args: [String]) -> (data: Data?, error: Int?) {
    let process = Process()
    let pipe = Pipe()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = args
    process.standardOutput = pipe
    process.standardError = errors
    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
    do { try process.run() } catch { return (nil, nil) }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeout)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let stderr = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    timeout.cancel()
    guard process.terminationStatus == 0 else {
        return (nil, String(decoding: stderr, as: UTF8.self).contains("-1743") ? -1743 : nil)
    }
    return (data, nil)
}
