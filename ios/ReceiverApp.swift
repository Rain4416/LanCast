import SwiftUI
import WebKit
#if DEBUG
import UIKit
#endif

@main struct ReceiverApp: App {
    var body: some Scene { WindowGroup { ReceiverView() } }
}

@MainActor private struct ReceiverView: View {
    @State private var receiver = Receiver()
    @State private var room = ""
    @State private var trim = 0.0
    @State private var status = ""
    @State private var listening: Task<Void, Never>?
    @State private var playerURL: URL?
    @State private var pageError = false
    @State private var showSettings = false
    #if DEBUG
    @State private var didTryTestRoom = false
    @State private var diagnostics: PlaybackDiagnostics?
    #endif

    var body: some View {
        NavigationStack {
            Group {
                if let playerURL, !pageError {
                    RoomPlayer(url: playerURL, listening: listening != nil, status: status,
                               trim: trim, toggle: toggle, failed: { pageError = true })
                } else {
                    connectionForm
                }
            }
            .navigationTitle("LanCast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if playerURL != nil && !pageError {
                    Button("连接与同步", systemImage: "slider.horizontal.3") { showSettings = true }
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    connectionForm
                        .navigationTitle("连接与同步")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("完成") { showSettings = false } }
                }
                .presentationDetents([.medium, .large])
            }
        }
        #if DEBUG
        .task {
            guard !didTryTestRoom,
                  let link = ProcessInfo.processInfo.environment["LANCAST_TEST_ROOM"],
                  ReceiverLink(link) != nil else { return }
            didTryTestRoom = true
            if ProcessInfo.processInfo.environment["LANCAST_TEST_DIAGNOSTICS"] == "1" {
                diagnostics = PlaybackDiagnostics()
            }
            room = link
            toggle()
        }
        #endif
    }

    private var connectionForm: some View {
        Form {
            Section {
                TextField("收听链接", text: $room)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(listening != nil)
                Button(listening == nil ? "开始收听" : "停止收听") { toggle() }
                    .disabled(listening == nil && ReceiverLink(room) == nil)
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                if pageError {
                    Button("重新加载播放器") { pageError = false }
                }
            }
            Section("出声补偿") {
                Stepper("\(Int(trim)) ms", value: $trim, in: -200...200)
                    .onChange(of: trim) { _, value in receiver.setTrim(value) }
            }
        }
    }

    private func toggle() {
        if let listening {
            listening.cancel()
            status = "正在停止"
            return
        }
        guard let link = ReceiverLink(room) else { return }
        if playerURL != link.player { pageError = false }
        playerURL = link.player
        showSettings = false
        status = "正在连接"
        listening = Task {
            defer { listening = nil }
            var observeAudio: (@Sendable () -> Void)?
            var observePacket: ((Data) -> Void)?
            var observeGaps: (@Sendable (AudioTimeline.RenderGaps) -> Void)?
            #if DEBUG
            let diagnostics = diagnostics
            if let diagnostics {
                observeAudio = { diagnostics.renderedSignal() }
                observePacket = { _ in diagnostics.receivedPacket() }
                observeGaps = { diagnostics.renderedGaps($0) }
            }
            let meter = Task {
                guard let diagnostics else { return }
                while !Task.isCancelled {
                    diagnostics.sample()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            defer { meter.cancel() }
            #endif
            do {
                try await receiver.listen(link, onReady: { status = "正在收听" },
                                          onReconnecting: {
                    status = "正在重新连接"
                    #if DEBUG
                    diagnostics?.write("reconnecting")
                    #endif
                }, verify: observePacket, checkOutput: observeAudio, checkGaps: observeGaps)
            }
            catch {
                #if DEBUG
                let failure = error as NSError
                diagnostics?.write("error \(failure.domain) \(failure.code)")
                #endif
                status = Task.isCancelled ? "已停止" : "连接中断，请重新收听。"
                return
            }
            status = "已停止"
        }
    }
}

@MainActor private struct RoomPlayer: UIViewRepresentable {
    let url: URL
    let listening: Bool
    let status: String
    let trim: Double
    let toggle: () -> Void
    let failed: () -> Void

    private static let script = Bundle.main.url(forResource: "NativePlayer", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "false"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.player = self
        if coordinator.requested != url {
            coordinator.requested = url
            coordinator.ready = false
            view.load(URLRequest(url: url))
        } else if coordinator.ready {
            updateState(view)
        }
    }

    private func updateState(_ view: WKWebView) {
        view.callAsyncJavaScript(
            "window.lancastNativePlayer(listening, caption, correction)",
            arguments: ["listening": listening, "caption": status, "correction": trim],
            in: nil, in: .page, completionHandler: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var player: RoomPlayer
        var requested: URL?
        var ready = false

        init(_ player: RoomPlayer) { self.player = player }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let destination = action.request.url
            if destination?.absoluteString == "lancast-native://listening" {
                decisionHandler(.cancel)
                if ready, action.sourceFrame.isMainFrame, view.url == requested { player.toggle() }
                return
            }
            decisionHandler(action.targetFrame?.isMainFrame == true && destination == requested ? .allow : .cancel)
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard view.url == requested else { return }
            let url = requested
            view.evaluateJavaScript(RoomPlayer.script) { [weak self, weak view] result, _ in
                guard let self, let view, requested == url, view.url == url else { return }
                ready = (result as? Bool) == true
                if ready { player.updateState(view) } else { player.failed() }
            }
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let failure = error as NSError
            guard failure.code != NSURLErrorCancelled,
                  failure.userInfo[NSURLErrorFailingURLErrorKey] as? URL == requested else { return }
            player.failed()
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { view.reload() }
    }
}

#if DEBUG
private final class PlaybackDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks = 0
    private var missing = 0
    private var busy = 0
    @MainActor private var packets = 0
    @MainActor private var lines: [String] = []

    @MainActor func receivedPacket() { packets += 1 }

    func renderedSignal() {
        guard lock.try() else { return }
        callbacks += 1
        lock.unlock()
    }

    func renderedGaps(_ gaps: AudioTimeline.RenderGaps) {
        guard lock.try() else { return }
        missing += gaps.missing
        busy += gaps.busy
        lock.unlock()
    }

    @MainActor func sample() {
        switch UIApplication.shared.applicationState {
        case .active: write("active")
        case .inactive: write("inactive")
        case .background: write("background")
        @unknown default: write("unknown")
        }
    }

    @MainActor func write(_ phase: String) {
        let (count, missing, busy) = lock.withLock { (callbacks, self.missing, self.busy) }
        lines.append("\(Int(localSeconds() * 1_000)) \(phase) \(count) \(packets) \(missing) \(busy)")
        if lines.count > 120 { lines.removeFirst() }
        let destination = URL.cachesDirectory.appendingPathComponent("lancast-test-audio.txt")
        try? Data(lines.joined(separator: "\n").utf8).write(to: destination, options: .atomic)
    }
}
#endif
