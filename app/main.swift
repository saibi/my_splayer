// Copyright (c) 2026 Youngmin Kim
// SPDX-License-Identifier: MIT

// 채널 목록, 재생, 자막 표시. 방송 받기와 자막 만들기는 engine/live.py가 한다 (LCP).
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

let python = "/opt/homebrew/bin/python3"

// MARK: - 채널 목록

struct Channel: Identifiable, Hashable {
    let id: Int
    let name: String
    let url: String
}

/// 기본 목록(iptv-org)에 호출 부호로 적힌 지역 방송의 이름 (DCL-Q2)
let stationNames = [
    "HLAJ-DTV": "제주MBC", "HLAM-DTV": "목포MBC", "HLAN-DTV": "춘천MBC", "HLAO-DTV": "MBC충북",
    "HLAQ-DTV": "MBC강원영동", "HLAT-DTV": "여수MBC", "HLAW-DTV": "안동MBC", "HLCG-DTV": "G1방송",
    "HLCN-DTV": "광주MBC", "HLCQ-DTV": "대전MBC", "HLCT-DTV": "대구MBC", "HLCX-DTV": "전주MBC",
    "HLDE-DTV": "TBC대구방송", "HLDG-DTV": "KNN부산경남방송", "HLDH-DTV": "KBC광주방송", "HLDP-DTV": "UBC울산방송",
    "HLDQ-DTV": "JTV전주방송", "HLDR-DTV": "CJB청주방송", "HLKJ-DTV": "JIBS제주방송", "HLKU-DTV": "부산MBC",
    "HLQS-DTV": "OBS경인TV",
]

/// m3u에서 이름과 http(s) 주소를 읽는다. 받은 파일이므로 이름의 제어 문자는 없앤다
func parsePlaylist(_ text: String) -> [Channel] {
    var channels: [Channel] = []
    var name: String?
    for raw in text.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if line.hasPrefix("#EXTINF") {
            var quoted = false  // 속성 값에도 쉼표가 있을 수 있다
            let comma = line.firstIndex { c in
                if c == "\"" { quoted.toggle() }
                return c == "," && !quoted
            }
            name = comma.map { String(line[line.index(after: $0)...]) }
        } else if !line.isEmpty, !line.hasPrefix("#") {
            // 제어 문자가 든 주소는 URL이 고쳐 읽어 통과시키지만 엔진에는 원문이 간다
            let clean = line.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            if clean, let url = URL(string: line), ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host {
                var title = String(String.UnicodeScalarView((name ?? "").unicodeScalars.filter {
                    !CharacterSet.controlCharacters.contains($0)
                })).trimmingCharacters(in: .whitespaces)
                let first = title.prefix { $0 != " " }
                if let station = stationNames[String(first)] { title = station + title.dropFirst(first.count) }
                channels.append(Channel(id: channels.count, name: title.isEmpty ? host : title, url: line))
            }
            name = nil
        }
    }
    return channels
}

/// 다 받기 전에 크기를 센다. limit을 넘으면 nil
func collect<Bytes: AsyncSequence>(_ bytes: Bytes, limit: Int) async throws -> Data? where Bytes.Element == UInt8 {
    var data = Data()
    for try await byte in bytes {
        guard data.count < limit else { return nil }
        data.append(byte)
    }
    return data
}

/// 실패하면 nil. 전체를 10초와 1MB로 제한한다
func download(_ url: URL) async -> Data? {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 10
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    guard let (bytes, response) = try? await session.bytes(from: url),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? await collect(bytes, limit: 1_000_000)
}

/// 목록을 받아 saved에 저장한다. 받지 못했거나 채널이 없으면 저장해 둔 마지막 목록을 준다
func fetchList(_ address: String, saved: URL) async -> [Channel] {
    if let url = URL(string: address), let data = await download(url) {
        let channels = parsePlaylist(String(decoding: data, as: UTF8.self))
        if !channels.isEmpty {
            try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: saved, options: .atomic)
            return channels
        }
    }
    guard let data = try? Data(contentsOf: saved) else { return [] }
    return parsePlaylist(String(decoding: data, as: UTF8.self))
}

// MARK: - 엔진과 주고받기

struct Message: Decodable {
    let type: String
    var id, session, have, need: Int?
    var start, end: Double?
    var url, text: String?
}

struct Cue {
    let start, end: Double
    let text: String
}

/// 세션마다 따로 둔 자막. 다시 연결하면 새 세션의 자막이 앞 세션을 재생하는 동안 미리 온다
struct Captions {
    private var cues: [Int: [Cue]] = [:]

    mutating func add(_ cue: Cue, session: Int) { cues[session, default: []].append(cue) }

    func text(session: Int, at time: Double) -> String {
        cues[session]?.last { $0.start <= time && time < $0.end }?.text ?? ""
    }

    /// 지난 자막을 버린다. 뒤 세션의 것은 둔다
    mutating func forget(before time: Double, session: Int) {
        cues = cues.filter { $0.key >= session }
        cues[session]?.removeAll { $0.end < time }
    }
}

/// engine/live.py 프로세스. 앱이 어떻게 끝나든 표준 입력이 닫혀 엔진도 스스로 정리하고 끝난다
final class Engine {
    private let process = Process()
    private let input = Pipe()
    private var buffer = Data()

    init(onMessage: @escaping (Message) -> Void, onExit: @escaping () -> Void) throws {
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", Bundle.main.resourceURL!.appendingPathComponent("engine/live.py").path]
        process.standardInput = input
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                DispatchQueue.main.async(execute: onExit)
                return
            }
            DispatchQueue.main.async { self?.receive(data, onMessage) }
        }
        try process.run()
    }

    private func receive(_ data: Data, _ onMessage: (Message) -> Void) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            if let message = try? JSONDecoder().decode(Message.self, from: buffer[buffer.startIndex..<end]) {
                onMessage(message)
            }
            buffer.removeSubrange(buffer.startIndex...end)
        }
    }

    func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(10)
        try? input.fileHandleForWriting.write(contentsOf: data)
    }
}

// MARK: - 재생

@MainActor
final class Model: ObservableObject {
    static let shared = Model()
    static let defaultBuffer = 30.0
    static let defaultList = "https://iptv-org.github.io/iptv/countries/kr.m3u"
    static let savedList = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("my_splayer/kr.m3u")  // 마지막에 받은 기본 목록

    @Published var channels: [Channel] = []
    @Published var selection: Int? { didSet { if selection != oldValue { open() } } }
    @Published var listNotice = ""     // 목록이 비어 있는 이유
    @Published var status = ""         // 재생 상태나 오류
    @Published var captionStatus = ""
    @Published var caption = ""
    @Published var ahead: Int?         // 남은 버퍼(초)
    @Published var paused = false
    @Published var fullScreen = false
    @Published var captionsOn = UserDefaults.standard.bool(forKey: "captions")

    let player = AVPlayer()
    private var fetching: Task<Void, Never>?  // 기본 목록 받기. 다른 목록을 열면 취소한다
    private var engine: Engine?
    private var request = 0            // 채널을 열 때마다 는다. 앞 채널의 늦은 메시지를 버리는 데 쓴다
    private var session = 0
    private var pending: Message?      // 다시 연결된 세션. 남은 버퍼를 다 재생하면 넘어간다
    private var captions = Captions()
    private var stalls = 0
    private var lastSecond = -1
    private var statusWatch: AnyCancellable?

    private init() {
        player.isMuted = UserDefaults.standard.bool(forKey: "muted")  // 오래 틀어 두는 시험용: open ... --args -muted YES
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        let center = NotificationCenter.default
        center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        }
        center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                if let self, let item, item === self.player.currentItem { self.failed(item) }
            }
        }
        center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stalls += 1
                self.log("멈춤 \(self.stalls)회째, 남은 버퍼 \(self.ahead ?? 0)초")
            }
        }
        if let path = UserDefaults.standard.string(forKey: "playlist") { load(path) } else { loadDefault() }
    }

    // MARK: 채널 목록

    func choosePlaylist() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["m3u", "m3u8"].compactMap { UTType(filenameExtension: $0) }
        panel.begin { [weak self] response in
            if response == .OK, let path = panel.url?.path { self?.load(path) }
        }
    }

    func load(_ path: String) {
        fetching?.cancel()
        selection = nil
        channels = []
        guard let data = FileManager.default.contents(atPath: path) else {
            listNotice = "목록 파일을 읽을 수 없습니다\n\(path)"
            return
        }
        channels = parsePlaylist(String(decoding: data, as: UTF8.self))
        listNotice = channels.isEmpty ? "채널이 없는 파일입니다\n\(path)" : ""
        if !channels.isEmpty { UserDefaults.standard.set(path, forKey: "playlist") }
    }

    /// iptv-org의 한국 채널 목록. 받지 못하면 마지막에 받은 것을 쓴다 (DCL)
    func loadDefault() {
        UserDefaults.standard.removeObject(forKey: "playlist")
        fetching?.cancel()
        selection = nil
        channels = []
        listNotice = "채널 목록을 받는 중"
        // 받기 실패를 시험할 때: open ... --args -listURL https://127.0.0.1:1/
        let address = UserDefaults.standard.string(forKey: "listURL") ?? Self.defaultList
        fetching = Task {
            let list = await fetchList(address, saved: Self.savedList)
            guard !Task.isCancelled else { return }
            channels = list
            listNotice = list.isEmpty ? "기본 채널 목록을 받지 못했습니다\n인터넷 연결을 확인하세요" : ""
        }
    }

    // MARK: 채널 열기

    func open() {
        request += 1
        clear()
        captions = Captions()
        status = ""
        guard let selection, channels.indices.contains(selection) else {
            engine?.send(["cmd": "close"])
            return
        }
        guard startEngine() else { return }
        status = "연결하는 중"
        let saved = UserDefaults.standard.double(forKey: "buffer")
        engine?.send(["cmd": "open", "id": request, "url": channels[selection].url,
                      "buffer": saved == 0 ? Self.defaultBuffer : saved])
    }

    private func clear() {
        player.replaceCurrentItem(with: nil)
        statusWatch = nil
        pending = nil
        caption = ""
        ahead = nil
        paused = false
    }

    private func startEngine() -> Bool {
        if engine != nil { return true }
        do {
            engine = try Engine(onMessage: { [weak self] message in
                MainActor.assumeIsolated { self?.receive(message) }
            }, onExit: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.engine = nil  // 다음에 채널을 열 때 다시 실행한다
                    self.request += 1
                    self.clear()
                    self.captionStatus = ""
                    if self.status.isEmpty || !self.status.contains("이미 실행") {
                        self.status = "엔진이 끝났습니다. 다시 연결(Command+R)을 누르세요"
                    }
                }
            })
        } catch {
            status = "Homebrew python을 실행할 수 없습니다 (brew install python)"
            return false
        }
        if captionsOn { engine?.send(["cmd": "captions", "on": true]) }
        return true
    }

    private func receive(_ message: Message) {
        if message.type == "status" {
            captionStatus = message.text ?? ""
            return
        }
        if message.type == "cue" {
            // 엔진이 채널을 바꾸기 전에 보낸 자막은 세션 번호가 지금보다 작다
            guard let number = message.session, let start = message.start, let end = message.end,
                  let text = message.text else { return }
            captions.add(Cue(start: start, end: end, text: text), session: number)
            return
        }
        guard message.id == nil || message.id == request else { return }
        switch message.type {
        case "buffering":
            if player.currentItem == nil { status = "버퍼 모으는 중 \(message.have ?? 0)/\(message.need ?? 0)초" }
        case "ready":
            if player.currentItem == nil { play(message) } else { pending = message }
        case "error":
            status = message.text ?? "오류"
        default:
            break
        }
    }

    // MARK: 재생

    private func play(_ message: Message) {
        guard let number = message.session, let url = message.url.flatMap(URL.init(string:)) else { return }
        session = number
        captions.forget(before: 0, session: number)
        lastSecond = -1
        let item = AVPlayerItem(url: url)
        statusWatch = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] state in
            MainActor.assumeIsolated {
                guard let self, let item, item === self.player.currentItem else { return }
                if state == .readyToPlay { self.begin(item) }
                if state == .failed { self.failed(item) }
            }
        }
        player.replaceCurrentItem(with: item)
    }

    /// 그냥 재생하면 방송 끝부분에서 시작해 버퍼가 없다. 받아 둔 가장 앞에서 시작한다
    private func begin(_ item: AVPlayerItem) {
        item.seek(to: oldest(item), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, item === self.player.currentItem else { return }
                self.status = ""
                self.player.play()
            }
        }
    }

    private func oldest(_ item: AVPlayerItem) -> CMTime {
        item.seekableTimeRanges.first?.timeRangeValue.start ?? .zero
    }

    private func failed(_ item: AVPlayerItem) {
        log("재생 실패 \(item.error.map(String.init(describing:)) ?? "")")
        let next = pending
        clear()
        if let next { return play(next) }
        request += 1  // 받기와 자막도 멈춘다
        engine?.send(["cmd": "close"])
        status = "재생할 수 없는 방송입니다: \(item.error?.localizedDescription ?? "")"
    }

    /// 끊긴 세션의 남은 버퍼를 다 재생했다
    private func ended() {
        let next = pending
        let message = status
        clear()
        status = message.isEmpty ? "다시 연결하는 중" : message
        if let next { play(next) }
    }

    func togglePause() {
        guard let item = player.currentItem else { return }
        paused.toggle()
        if !paused, player.currentTime() < oldest(item) {  // 오래 멈춰서 지워진 부분은 건너뛴다
            item.seek(to: oldest(item), completionHandler: nil)
        }
        paused ? player.pause() : player.play()
    }

    func toggleCaptions() {
        captionsOn.toggle()
        UserDefaults.standard.set(captionsOn, forKey: "captions")
        engine?.send(["cmd": "captions", "on": captionsOn])
        if !captionsOn { caption = "" }  // 만들어 둔 자막은 다시 켤 때 쓴다
    }

    private func tick(_ time: Double) {
        guard let item = player.currentItem, time.isFinite else { return }
        let text = captionsOn ? captions.text(session: session, at: time) : ""
        if text != caption { caption = text }
        guard Int(time) != lastSecond else { return }
        lastSecond = Int(time)
        engine?.send(["cmd": "pos", "session": session, "t": time])
        ahead = item.seekableTimeRanges.last.map { max(0, Int($0.timeRangeValue.end.seconds - time)) }
        captions.forget(before: time - 60, session: session)
        if lastSecond % 60 == 0 { log("재생 \(lastSecond)초, 남은 버퍼 \(ahead ?? 0)초, 멈춤 \(stalls)회") }
    }

    private func log(_ text: String) {
        engine?.send(["cmd": "log", "text": text])
    }
}

// MARK: - 화면

struct VideoView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.backgroundColor = .black
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

struct ContentView: View {
    @ObservedObject var model = Model.shared
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(model.channels, selection: $model.selection) { Text($0.name) }
                .overlay { if model.channels.isEmpty { openPrompt } }
                .navigationSplitViewColumnWidth(min: 160, ideal: 200)
        } detail: {
            VStack(spacing: 0) {
                video
                if !model.fullScreen { statusBar }
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .toolbar(model.fullScreen ? .hidden : .automatic, for: .windowToolbar)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            model.fullScreen = true
            columns = .detailOnly
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            model.fullScreen = false
            columns = .all
        }
    }

    private var openPrompt: some View {
        VStack(spacing: 12) {
            Text(model.listNotice)
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("기본 채널 목록") { model.loadDefault() }
            Button("m3u 파일 열기") { model.choosePlaylist() }
        }.padding()
    }

    private var video: some View {
        GeometryReader { area in
            ZStack(alignment: .bottom) {
                VideoView(player: model.player)
                if !model.status.isEmpty {
                    Text(model.status).font(.title3).foregroundStyle(.white).padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !model.caption.isEmpty {
                    Text(model.caption)
                        .font(.system(size: max(16, area.size.height * 0.05), weight: .medium))
                        .foregroundStyle(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, area.size.width * 0.08)
                        .padding(.bottom, area.size.height * 0.05)
                }
            }
        }
        .background(.black)
    }

    private var statusBar: some View {
        HStack(spacing: 16) {
            Button(model.paused ? "재생" : "일시정지") { model.togglePause() }.disabled(model.ahead == nil)
            if let ahead = model.ahead { Text("버퍼 \(ahead)초").monospacedDigit() }
            Spacer()
            Text(model.captionStatus).foregroundStyle(.secondary).lineLimit(1)
            Toggle("자막", isOn: Binding(get: { model.captionsOn }, set: { _ in model.toggleCaptions() }))
        }
        .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
    }
}

struct SettingsView: View {
    @AppStorage("buffer") private var buffer = Model.defaultBuffer

    var body: some View {
        Form {
            Slider(value: $buffer, in: 10...90, step: 5) { Text("버퍼 \(Int(buffer))초").monospacedDigit() }
            Text("길수록 끊김에 강하지만 시작이 늦습니다. 90초면 1분 넘게 기다릴 수 있습니다. 다음에 채널을 열 때부터 적용됩니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 420)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct SplayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = Model.shared

    var body: some Scene {
        Window("my_splayer", id: "main") { ContentView() }
            .defaultSize(width: 1100, height: 600)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("m3u 파일 열기...") { model.choosePlaylist() }.keyboardShortcut("o")
                    Button("기본 채널 목록") { model.loadDefault() }
                }
                CommandMenu("재생") {
                    Button(model.paused ? "재생" : "일시정지") { model.togglePause() }.keyboardShortcut(.space, modifiers: [])
                    Button(model.captionsOn ? "자막 끄기" : "자막 켜기") { model.toggleCaptions() }
                        .keyboardShortcut("c", modifiers: [])
                    Button("전체 화면") { NSApp.keyWindow?.toggleFullScreen(nil) }.keyboardShortcut("f", modifiers: [])
                    Button("다시 연결") { model.open() }.keyboardShortcut("r").disabled(model.selection == nil)
                }
            }
        Settings { SettingsView() }
    }
}

// MARK: - 자체 검증 (--self-check)

func selfCheck() {
    let list = parsePlaylist("""
    \u{FEFF}#EXTM3U\r
    # 설명\r
    #EXTINF:-1 tvg-name="a, b" group-title="G",채널\u{0007} 1 (1080p)\r
    https://example.com/1.m3u8\r
    #EXTINF:-1,나쁜 주소
    file:///etc/passwd
    http://example.com/2.m3u8
    #EXTINF:-1,마지막
    #EXTVLCOPT:x=1
    HTTPS://example.com/3.m3u8
    """)
    precondition(list.map(\.name) == ["채널 1 (1080p)", "example.com", "마지막"], "\(list)")
    precondition(list.map(\.id) == [0, 1, 2])
    precondition(parsePlaylist("").isEmpty)

    let stations = """
    #EXTINF:-1 tvg-id="HLANDTV.kr@SD",HLAN-DTV (480p) [Not 24/7]
    https://example.com/1.m3u8
    #EXTINF:-1,HLAO-DTV
    https://example.com/2.m3u8
    #EXTINF:-1 http-referrer="http://example.com/",TV HLAN-DTV
    #EXTVLCOPT:http-referrer=http://example.com/
    https://example.com/3.m3u8
    """
    precondition(parsePlaylist(stations).map(\.name) == ["춘천MBC (480p) [Not 24/7]", "MBC충북", "TV HLAN-DTV"])
    precondition(parsePlaylist("https://example.com/a\u{0}b\nhttps://example.com/ok").map(\.url) == ["https://example.com/ok"])

    let saved = FileManager.default.temporaryDirectory.appendingPathComponent("my_splayer-check-\(getpid()).m3u")
    let refused = "https://127.0.0.1:1/"  // 바로 거절되는 주소
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let bytes = AsyncStream<UInt8> { stream in
            for _ in 0..<5 { stream.yield(65) }
            stream.finish()
        }
        let fits = try! await collect(bytes, limit: 5)
        precondition(fits?.count == 5)
        let endless = AsyncStream<UInt8> { 65 }  // 끝까지 받으려 하면 여기서 멈춘다
        let tooBig = try! await collect(endless, limit: 5)
        precondition(tooBig == nil)

        let none = await fetchList(refused, saved: saved)
        precondition(none.isEmpty)
        try! Data(stations.utf8).write(to: saved)
        let last = await fetchList(refused, saved: saved)
        precondition(last.count == 3)
        try? FileManager.default.removeItem(at: saved)
        done.signal()
    }
    done.wait()

    let line = #"{"type":"cue","session":3,"start":1.5,"end":4,"text":"안녕"}"#
    let message = try! JSONDecoder().decode(Message.self, from: Data(line.utf8))
    precondition(message.session == 3 && message.start == 1.5 && message.text == "안녕" && message.id == nil)

    var captions = Captions()
    captions.add(Cue(start: 1, end: 5, text: "a"), session: 1)
    captions.add(Cue(start: 4, end: 6, text: "b"), session: 1)
    captions.add(Cue(start: 0, end: 3, text: "c"), session: 2)  // 세션 1을 재생하는 동안 미리 온 자막
    precondition([0.5, 1, 4.5, 6].map { captions.text(session: 1, at: $0) } == ["", "a", "b", ""])
    captions.forget(before: 5.5, session: 1)
    precondition(captions.text(session: 1, at: 4.2) == "b" && captions.text(session: 1, at: 2) == "")
    captions.forget(before: 0, session: 2)
    precondition(captions.text(session: 1, at: 4.5) == "" && captions.text(session: 2, at: 1) == "c")
    print("self-check: OK")
}

if CommandLine.arguments.contains("--self-check") {
    selfCheck()
} else {
    signal(SIGPIPE, SIG_IGN)  // 엔진이 먼저 끝나도 앱은 죽지 않게
    SplayerApp.main()
}
