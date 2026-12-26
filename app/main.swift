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
    var id: Int
    let name: String
    let url: String
    var referrer = "", agent = ""  // 목록에 적힌 추가 헤더. 있어야만 열리는 채널이 있다

    /// 이것이 같으면 같은 채널이다. 이름과 id는 목록마다 다르다 (FAV)
    /// String끼리 비교하면 조합형과 완성형 한글처럼 서버에는 다른 주소가 같다고 나온다
    var key: [[UInt8]] { [url, referrer, agent].map { Array($0.utf8) } }

    /// 자동으로 만들어진 것은 조합형과 완성형 주소를 같다고 보아, 주소가 바뀌어도 화면이 옛 채널을 쥐고 있을 수 있다 (FMG)
    static func == (a: Channel, b: Channel) -> Bool { a.id == b.id && a.name == b.name && a.key == b.key }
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

/// m3u의 줄. 앞뒤의 공백과 BOM을 뺀다
func playlistLines(_ text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))) }
}

/// m3u에서 이름과 http(s) 주소를 읽는다. 받은 파일이므로 이름의 제어 문자는 없앤다
func parsePlaylist(_ text: String) -> [Channel] {
    var channels: [Channel] = []
    var name: String?
    var options: [String: String] = [:]
    for line in playlistLines(text) {
        if line.hasPrefix("#EXTINF") {
            var quoted = false  // 속성 값에도 쉼표가 있을 수 있다
            let comma = line.firstIndex { c in
                if c == "\"" { quoted.toggle() }
                return c == "," && !quoted
            }
            name = comma.map { String(line[line.index(after: $0)...]) }
            options = [:]  // 앞 항목에 주소가 없었으면 그 헤더가 남아 있다
        } else if line.hasPrefix("#EXTVLCOPT:"), let equal = line.firstIndex(of: "=") {
            let value = String(line[line.index(after: equal)...])
            if value.count <= 1000, value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                options[String(line[..<equal].dropFirst("#EXTVLCOPT:".count))] = value
            }
        } else if !line.isEmpty, !line.hasPrefix("#") {
            // 제어 문자가 든 주소는 URL이 고쳐 읽어 통과시키지만 엔진에는 원문이 간다
            func clean(_ text: String) -> Bool {
                !text.contains(where: \.isNewline) && text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            }
            // host는 %0A를 줄바꿈으로 바꿔 준다. 이름으로 쓰므로 함께 검사한다
            if clean(line), let url = URL(string: line), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
               let host = url.host, !host.isEmpty, clean(host) {
                var title = String(String.UnicodeScalarView((name ?? "").unicodeScalars.filter {
                    !CharacterSet.controlCharacters.contains($0)
                })).trimmingCharacters(in: .whitespaces)
                let first = title.prefix { $0 != " " }
                if let station = stationNames[String(first)] { title = station + title.dropFirst(first.count) }
                // ffmpeg는 소문자 스킴만 안다
                channels.append(Channel(id: channels.count, name: title.isEmpty ? host : title, url: scheme + line.dropFirst(scheme.count),
                                        referrer: options["http-referrer"] ?? "", agent: options["http-user-agent"] ?? ""))
            }
            name = nil
            options = [:]
        }
    }
    return channels
}

/// parsePlaylist로 다시 읽을 수 있는 m3u
func playlistText(_ channels: [Channel]) -> String {
    channels.map { channel in
        "#EXTINF:-1,\(channel.name)\n"
            + (channel.referrer.isEmpty ? "" : "#EXTVLCOPT:http-referrer=\(channel.referrer)\n")
            + (channel.agent.isEmpty ? "" : "#EXTVLCOPT:http-user-agent=\(channel.agent)\n")
            + channel.url + "\n"
    }.joined()
}

/// KBS 온에어의 채널 목록. 뒤에 "/channel_code/<코드>"를 붙이면 채널 하나의 방송 주소를 준다 (KBS)
let kbsAPI = "https://cfpwwwapi.kbs.co.kr/api/v1/landing/live"

/// kbsAPI의 응답에서 TV와 지역국 1TV를 읽는다. 방송 주소는 곧 만료되므로 채널의 주소는 API 주소다.
/// 엔진(kbs.py)이 연결할 때마다 방송 주소로 바꾼다
func parseKBS(_ text: String) -> [Channel] {
    let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    let groups = (root?["channel"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    let items = groups.flatMap { $0["channel_master"] as? [Any] ?? [] }.compactMap { $0 as? [String: Any] }
    return numbered(items.compactMap { item in
        guard let type = item["channel_type"] as? String, let code = item["channel_code"] as? String,
              let title = item["title"] as? String, type == "TV" || type == "COUNTRY" && code.hasSuffix("_11"),
              code.range(of: #"\A[A-Za-z0-9_]+\z"#, options: .regularExpression) != nil else { return nil }
        // U+2028처럼 제어 문자가 아닌 줄바꿈도 없애야 즐겨찾기를 저장할 때 이름이 새 줄을 만들지 않는다
        let unsafe = CharacterSet.controlCharacters.union(.newlines)
        let name = String(String.UnicodeScalarView(title.unicodeScalars.filter { !unsafe.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return nil }
        return Channel(id: 0, name: name.hasPrefix("KBS") ? name : "KBS " + name, url: "\(kbsAPI)/channel_code/\(code)")
    })
}

/// 순서대로 id를 다시 매긴다. 한 목록에서 id가 겹치면 다른 채널이 선택된다
func numbered(_ channels: [Channel]) -> [Channel] {
    channels.enumerated().map { index, channel in
        var channel = channel
        channel.id = index
        return channel
    }
}

/// 없는 채널만 list의 순서대로 맨 뒤에 넣는다. 화면의 목록이 가리키고 있으므로 있던 것의 id는 바꾸지 않는다
func merged(_ favorites: [Channel], _ list: [Channel]) -> [Channel] {
    var result = favorites, known = Set(favorites.map(\.key))
    var id = (favorites.map(\.id).max() ?? -1) + 1
    for channel in list where known.insert(channel.key).inserted {
        result.append(Channel(id: id, name: channel.name, url: channel.url, referrer: channel.referrer, agent: channel.agent))
        id += 1
    }
    return result
}

/// 없으면 맨 뒤에 넣고 있으면 뺀다
func toggled(_ favorites: [Channel], _ channel: Channel) -> [Channel] {
    let rest = favorites.filter { $0.key != channel.key }
    return rest.count < favorites.count ? rest : merged(rest, [channel])
}

/// 즐겨찾기 백업 파일. 다른 플레이어에서도 열린다 (FMG)
func backupText(_ favorites: [Channel]) -> String { "#EXTM3U\n" + playlistText(favorites) }

/// 채널 목록이 아니라 HLS 방송 하나의 재생목록인지. parsePlaylist는 그 안의 영상 조각을 채널로 읽는다
func isStream(_ text: String) -> Bool {
    playlistLines(text).contains { $0.hasPrefix("#EXT-X-TARGETDURATION") || $0.hasPrefix("#EXT-X-STREAM-INF") }
}

struct Refused: LocalizedError { let errorDescription: String? }

/// 즐겨찾기로 복원할 파일의 채널 (중복 제외). 바꾸면 지금 목록이 없어지므로 미심쩍은 파일은 받지 않는다 (FMG)
func readBackup(_ data: Data) throws -> [Channel] {
    // String(decoding:as:)은 다른 인코딩의 이름과 주소를 깨진 채로 읽는다
    guard let text = String(data: data, encoding: .utf8) else { throw Refused(errorDescription: "UTF-8로 저장된 파일이 아닙니다.") }
    if isStream(text) { throw Refused(errorDescription: "채널 목록이 아닙니다. 방송 하나의 재생목록입니다.") }
    let list = merged([], parsePlaylist(text))
    if list.isEmpty { throw Refused(errorDescription: "채널이 없는 파일입니다.") }
    return list
}

struct Country: Identifiable {
    let id: String  // iptv-org의 코드. 영국만 표준(GB)과 달리 UK다
    let name, english: String
}

/// iptv-org에 채널 목록이 있는 곳 (2026-12-25). 한국어 이름순이고 전체와 국제가 맨 앞이다
let countries: [Country] = {
    let codes = """
    AD AE AF AG AL AM AO AR AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BN BO BQ BR BS BY BZ CA CD CG CH CI CL
    CM CN CO CR CU CV CW CY CZ DE DK DO DZ EC EE EG EH ER ES ET FI FJ FO FR GE GF GG GH GL GM GN GP GQ GR GT
    GU GY HK HN HR HT HU ID IE IL IN IQ IR IS IT JM JO JP KE KG KH KM KN KP KR KW KZ LA LB LC LI LK LT LU LV
    LY MA MC MD ME MG MK ML MM MN MO MQ MR MT MU MV MW MX MY MZ NA NC NE NG NI NL NO NP NZ OM PA PE PF PG PH
    PK PL PR PS PT PY QA RE RO RS RU RW SA SD SE SG SI SK SL SM SN SO SR SS SV SX SY TD TG TH TJ TM TN TR TT
    TW TZ UA UG UK US UY UZ VA VC VE VG VN WS XK YE ZA ZW
    """
    let korean = Locale(identifier: "ko"), english = Locale(identifier: "en")
    let list = codes.split(whereSeparator: \.isWhitespace).map { code in
        let region = code == "UK" ? "GB" : String(code)
        return Country(id: String(code), name: korean.localizedString(forRegionCode: region) ?? region,
                       english: english.localizedString(forRegionCode: region) ?? region)
    }
    return [Country(id: "ALL", name: "전체", english: "All"), Country(id: "INT", name: "국제", english: "International")]
        + list.sorted { $0.name.compare($1.name, locale: korean) == .orderedAscending }
}()

/// 전체는 국가별 목록과 다른 곳에 있다 (FMG)
func listAddress(_ country: String) -> String {
    "https://iptv-org.github.io/iptv/" + (country == "ALL" ? "index.m3u" : "countries/\(country.lowercased()).m3u")
}

/// iptv-org 목록 앞에 KBS를 붙이는 곳 (AKS)
func hasKBS(_ country: String) -> Bool { ["ALL", "KR"].contains(country) }

/// 한국어나 영어 이름의 일부, 또는 코드로 찾는다. 코드가 맞는 것, 이름의 앞부분이 맞는 것이 먼저다
func findCountries(_ text: String) -> [Country] {
    let text = text.trimmingCharacters(in: .whitespaces)
    if text.isEmpty { return countries }
    func rank(_ country: Country) -> Int? {
        if country.id.caseInsensitiveCompare(text) == .orderedSame { return 0 }
        let at = [country.name, country.english].compactMap { name in
            name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]).map { $0.lowerBound == name.startIndex }
        }
        return at.isEmpty ? nil : at.contains(true) ? 1 : 2
    }
    return (0...2).flatMap { wanted in countries.filter { rank($0) == wanted } }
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

/// 실패하면 nil. 전체를 10초와 10MB로 제한한다. 모든 채널의 목록이 2.6MB다 (2026-12-26)
func download(_ url: URL) async -> Data? {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = 10
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    guard let (bytes, response) = try? await session.bytes(from: url),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? await collect(bytes, limit: 10_000_000)
}

/// 목록을 받아 saved에 저장한다. 받지 못했거나 채널이 없으면 저장해 둔 마지막 목록을 준다
func fetchList(_ address: String, saved: URL, parse: (String) -> [Channel] = parsePlaylist) async -> [Channel] {
    if let url = URL(string: address), let data = await download(url) {
        let channels = parse(String(decoding: data, as: UTF8.self))
        if !channels.isEmpty {
            try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: saved, options: .atomic)
            return channels
        }
    }
    guard let data = try? Data(contentsOf: saved) else { return [] }
    return parse(String(decoding: data, as: UTF8.self))
}

// MARK: - 창 크기

/// 영상이 target 크기로 보이는 창. 화면보다 크면 비율을 지키며 줄이고, 왼쪽 위를 되도록 그대로 둔다
func resized(window: NSRect, video: NSSize, target: NSSize, screen: NSRect) -> NSRect {
    let extra = NSSize(width: window.width - video.width, height: window.height - video.height)
    let scale = min(1, (screen.width - extra.width) / target.width, (screen.height - extra.height) / target.height)
    let size = NSSize(width: (target.width * scale).rounded() + extra.width,
                      height: (target.height * scale).rounded() + extra.height)
    return NSRect(origin: NSPoint(x: min(max(window.minX, screen.minX), screen.maxX - size.width),
                                  y: min(max(window.maxY - size.height, screen.minY), screen.maxY - size.height)), size: size)
}

/// 화면 가로를 다 쓰는 창. 사이드바는 없다고 본다. 높이가 모자라면 영상 양옆이 남는다
func fitted(window: NSRect, video: NSSize, aspect: Double, screen: NSRect) -> NSRect {
    let height = min((screen.width / aspect).rounded() + window.height - video.height, screen.height)
    let y = min(max(window.maxY - height, screen.minY), screen.maxY - height)
    return NSRect(x: screen.minX, y: y, width: screen.width, height: height)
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

/// 잠깐 보여주는 표시를 끈다. 다시 켜면 시간을 처음부터 센다
@MainActor
final class HideTimer {
    private var task: Task<Void, Never>?
    private var hide: (() -> Void)?

    func start(_ seconds: Double, _ hide: @escaping () -> Void) {
        task?.cancel()
        self.hide = hide
        task = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { finish() }
        }
    }

    /// 시간이 남았어도 바로 끈다
    func finish() {
        task?.cancel()
        hide?()
        hide = nil
    }
}

@MainActor
final class Model: ObservableObject {
    static let shared = Model()
    static let defaultBuffer = 30.0

    @Published var channels: [Channel] = []
    @Published private(set) var selection: Int?    // 목록에서 선택된 행. 재생하는 채널은 current다
    @Published private(set) var current: Channel?  // 지금 목록에 없을 수도 있다 (FAV-Q2)
    @Published var listNotice = ""     // 목록이 비어 있는 이유
    @Published private(set) var favorites = parsePlaylist(UserDefaults.standard.string(forKey: "favorites") ?? "")
    @Published private(set) var showingFavorites = UserDefaults.standard.bool(forKey: "showFavorites") {
        didSet { UserDefaults.standard.set(showingFavorites, forKey: "showFavorites") }
    }
    @Published var managing = false    // 즐겨찾기 관리 시트 (FMG)
    @Published var country = UserDefaults.standard.string(forKey: "country")
        .flatMap { code in countries.first { $0.id == code } } ?? countries.first { $0.id == "KR" }!
    @Published var ownList = false     // 국가 목록 대신 사용자의 m3u 파일을 열었다
    @Published var search = ""
    @Published var columns = NavigationSplitViewVisibility.all {
        didSet { if columns != .detailOnly { fittedWidth = false } }  // 사이드바가 다시 보이면 5는 끝났다
    }
    @Published var status = ""         // 재생 상태나 오류
    @Published var captionStatus = ""
    @Published var caption = ""
    @Published var ahead: Int?         // 남은 버퍼(초). 엔진이 알려준다
    @Published var paused = false
    @Published var started = false     // 재생이 시작된 뒤 잠깐. "재생 중"을 보여준다
    @Published var filling = ""        // 재생 중에 자막을 켜서 버퍼를 모으는 동안의 안내. 비어 있지 않으면 재생을 멈춘다
    @Published var muted = false
    @Published var notice = ""         // 영상 위에 잠깐 보여주는 볼륨
    @Published var fullScreen = false
    @Published var captionsOn = UserDefaults.standard.bool(forKey: "captions")

    let player = AVPlayer()
    weak var videoView: NSView?
    private let noticeTimer = HideTimer(), startedTimer = HideTimer()
    private var playing: AnyCancellable?
    private var skipFilling = false    // 기다리지 않기로 했다. 늦게 온 fill을 버린다
    private var fittedWidth = false    // 5를 눌러 사이드바를 숨겼다
    private var sizing: Task<Void, Never>?
    private var settled = ContinuousClock.now  // 사이드바가 다 움직이는 때
    private var fetching: Task<Void, Never>?  // 기본 목록 받기. 다른 목록을 열면 취소한다
    private var engine: Engine?
    private var request = 0            // 채널을 열 때마다 는다. 앞 채널의 늦은 메시지를 버리는 데 쓴다
    private var session = 0
    private var pending: Message?      // 다시 연결된 세션. 남은 버퍼를 다 재생하면 넘어간다
    private var captions = Captions()
    private var stalls = 0
    private var lastSecond = -1
    private var placed = false         // 새 세션을 맨 앞으로 옮겼다. 그 전의 재생 위치는 방송 끝 쪽이라 쓰지 않는다
    private var statusWatch: AnyCancellable?

    private init() {
        muted = UserDefaults.standard.bool(forKey: "muted")  // 오래 틀어 두는 시험용: open ... --args -muted YES
        player.isMuted = muted
        player.volume = UserDefaults.standard.object(forKey: "volume") as? Float ?? 1
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        // play()를 부른 때가 아니라 실제로 재생되는 때를 따른다. 데이터를 기다리거나 버퍼가 바닥나면 playing이 아니다 (ICN)
        playing = player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).removeDuplicates()
            .sink { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard state == .playing else { return self.startedTimer.finish() }
                    self.started = true
                    self.startedTimer.start(5) { [weak self] in self?.started = false }
                }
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
        showFavorites(showingFavorites)
    }

    // MARK: 채널 목록

    /// 목록을 바꾼다. 보던 채널은 계속 재생하고, 새 목록에도 있으면 선택해 보여준다 (FAV-Q2)
    private func show(_ list: [Channel], ifEmpty notice: String) {
        channels = list
        listNotice = list.isEmpty ? notice : ""
        selection = list.first { $0.key == current?.key }?.id
    }

    /// 끄면 마지막에 연 m3u 파일이나 국가의 목록으로 돌아간다 (FAV-Q1)
    func showFavorites(_ on: Bool) {
        let path = UserDefaults.standard.string(forKey: "playlist")
        guard on else {
            if let path { load(path) } else { loadCountry() }
            return
        }
        fetching?.cancel()
        search = ""
        showingFavorites = true
        ownList = path != nil  // 국가 버튼에는 끄면 돌아갈 목록이 보인다
        listFavorites()
    }

    private func listFavorites() {
        show(favorites, ifEmpty: "즐겨찾기가 없습니다\n채널을 오른쪽 클릭해 추가하세요")
    }

    /// 즐겨찾기를 바꾸는 유일한 곳
    private func save(_ list: [Channel]) {
        favorites = list
        UserDefaults.standard.set(playlistText(list), forKey: "favorites")
        if showingFavorites { listFavorites() }
    }

    func toggleFavorite(_ channel: Channel) { save(toggled(favorites, channel)) }

    func removeFavorites(_ ids: Set<Int>) { save(favorites.filter { !ids.contains($0.id) }) }

    func moveFavorites(from: IndexSet, to: Int) {
        var list = favorites
        list.move(fromOffsets: from, toOffset: to)
        save(list)
    }

    /// replacing이면 지금 목록을 버린다 (FMG-Q2)
    func restoreFavorites(_ list: [Channel], replacing: Bool) { save(merged(replacing ? [] : favorites, list)) }

    func playlistPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["m3u", "m3u8"].compactMap { UTType(filenameExtension: $0) }
        return panel
    }

    func choosePlaylist() {
        let panel = playlistPanel()
        panel.begin { [weak self] response in
            if response == .OK, let path = panel.url?.path { self?.load(path) }
        }
    }

    func load(_ path: String) {
        fetching?.cancel()
        search = ""
        showingFavorites = false
        ownList = true
        guard let data = FileManager.default.contents(atPath: path) else {
            return show([], ifEmpty: "목록 파일을 읽을 수 없습니다\n\(path)")
        }
        show(parsePlaylist(String(decoding: data, as: UTF8.self)), ifEmpty: "채널이 없는 파일입니다\n\(path)")
        if !channels.isEmpty { UserDefaults.standard.set(path, forKey: "playlist") }
    }

    func choose(_ chosen: Country) {
        country = chosen
        UserDefaults.standard.set(chosen.id, forKey: "country")
        loadCountry()
    }

    /// 고른 국가의 iptv-org 채널 목록. 한국과 전체면 KBS를 앞에 붙인다. 받지 못하면 마지막에 받은 것을 쓴다 (DCL, QSK, KBS, AKS)
    func loadCountry() {
        UserDefaults.standard.removeObject(forKey: "playlist")
        fetching?.cancel()
        search = ""
        showingFavorites = false
        ownList = false
        show([], ifEmpty: "채널 목록을 받는 중")
        let code = country.id.lowercased()
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("my_splayer")
        // 받기 실패를 시험할 때: open ... --args -listURL https://127.0.0.1:1/ -kbsURL https://127.0.0.1:1/
        let kbsAddress = UserDefaults.standard.string(forKey: "kbsURL") ?? kbsAPI
        let address = UserDefaults.standard.string(forKey: "listURL")
            ?? listAddress(country.id)
        fetching = Task {
            async let kbs = hasKBS(country.id)
                ? await fetchList(kbsAddress, saved: folder.appendingPathComponent("kbs.json"), parse: parseKBS) : []
            let others = await fetchList(address, saved: folder.appendingPathComponent("\(code).m3u"))
            let list = numbered(await kbs + others)
            guard !Task.isCancelled else { return }
            show(list, ifEmpty: "\(country.name) 채널 목록을 받지 못했습니다\n인터넷 연결을 확인하세요")
        }
    }

    func focusSearch() {
        columns = .all
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in  // 숨긴 사이드바가 나온 뒤
            func find(_ view: NSView) -> NSSearchField? {
                view as? NSSearchField ?? view.subviews.lazy.compactMap(find).first
            }
            if let window = videoView?.window, let field = window.contentView?.superview.flatMap(find) {
                window.makeFirstResponder(field)
            }
        }
    }

    // MARK: 채널 열기

    /// 사용자가 목록에서 행을 골랐다. 빈 곳을 눌러 선택이 풀리면(nil) 보던 채널을 계속 재생한다
    func pick(_ id: Int?) {
        if id == selection { return }
        selection = id
        guard let channel = channels.first(where: { $0.id == id }) else { return }
        current = channel
        open()
    }

    /// 방송 받기까지 끝낸다 (FAV-Q4)
    func stop() {
        current = nil
        selection = nil
        open()
    }

    /// current를 처음부터 연다. 없으면 받던 것을 끝낸다
    func open() {
        request += 1
        clear()
        captions = Captions()
        status = ""
        guard let channel = current else {
            engine?.send(["cmd": "close"])
            return
        }
        guard startEngine() else { return }
        status = "연결하는 중"
        let saved = UserDefaults.standard.double(forKey: "buffer")
        engine?.send(["cmd": "open", "id": request, "url": channel.url, "referrer": channel.referrer, "agent": channel.agent,
                      "buffer": saved == 0 ? Self.defaultBuffer : saved])
    }

    private func clear() {
        player.replaceCurrentItem(with: nil)
        statusWatch = nil
        pending = nil
        caption = ""
        ahead = nil
        paused = false
        filling = ""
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
            captionStatus = captionsOn ? message.text ?? "" : ""  // 끈 뒤에 늦게 온 문구는 버린다
            return
        }
        if message.type == "cue" {
            // 엔진이 채널을 바꾸기 전에 보낸 자막은 세션 번호가 지금보다 작다
            guard let number = message.session, let start = message.start, let end = message.end,
                  let text = message.text else { return }
            captions.add(Cue(start: start, end: end, text: text), session: number)
            return
        }
        if ["ahead", "fill", "filled"].contains(message.type) {
            guard message.session == session, player.currentItem != nil else { return }
            if let have = message.have { ahead = have }
            if message.type == "fill", captionsOn, !skipFilling {
                filling = "자막 준비 중 \(message.have ?? 0)/\(message.need ?? 0)초 (Space: 바로 재생)"
                player.pause()
            }
            if message.type == "filled" { endFilling() }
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
        placed = false
        let item = AVPlayerItem(url: url)
        statusWatch = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] state in
            MainActor.assumeIsolated {
                guard let self, let item, item === self.player.currentItem else { return }
                if state == .readyToPlay { self.begin(item) }
                if state == .failed { self.failed(item) }
            }
        }
        player.replaceCurrentItem(with: item)
        // 넘어간 것을 바로 알린다. 늦으면 엔진이 이 세션을 쓰지 않는 것으로 보고 지울 수 있다
        engine?.send(["cmd": "pos", "session": session, "t": 0])
    }

    /// 그냥 재생하면 방송 끝부분에서 시작해 버퍼가 없다. 받아 둔 가장 앞에서 시작한다
    private func begin(_ item: AVPlayerItem) {
        // macOS 15는 재생 전에 0초로 옮기라고 하면, 옮기지 않고 성공했다고 답한다. 그래서 0.1초 뒤로 옮긴다 (AIR)
        let start = oldest(item) + CMTime(value: 1, timescale: 10)
        item.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, item === self.player.currentItem else { return }
                self.placed = true
                self.status = ""
                self.resume()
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

    /// 사용자가 멈췄거나 자막을 준비하는 중. Space를 누르면 재생한다
    var waiting: Bool { paused || !filling.isEmpty }

    private func resume() {
        if !waiting { player.play() }
    }

    private func endFilling() {
        if filling.isEmpty { return }
        filling = ""
        resume()
    }

    func togglePause() {
        guard let item = player.currentItem else { return }
        if !filling.isEmpty {
            skipFilling = true
            engine?.send(["cmd": "play"])
            paused = false
            return endFilling()
        }
        paused.toggle()
        if !paused, player.currentTime() < oldest(item) {  // 오래 멈춰서 지워진 부분은 건너뛴다
            item.seek(to: oldest(item), completionHandler: nil)
        }
        paused ? player.pause() : player.play()
    }

    // MARK: 볼륨

    func changeVolume(_ steps: Float) {
        player.volume = ((min(max(player.volume + steps * 0.05, 0), 1)) * 20).rounded() / 20
        UserDefaults.standard.set(player.volume, forKey: "volume")
        setMuted(false)
    }

    func setMuted(_ on: Bool) {
        muted = on
        player.isMuted = on
        notice = on ? "음소거" : "볼륨 \(Int((player.volume * 100).rounded()))%"
        noticeTimer.start(1.2) { [weak self] in self?.notice = "" }
    }

    // MARK: 창 크기

    private var aspect: Double {
        let size = player.currentItem?.presentationSize ?? .zero
        return size.width > 0 && size.height > 0 ? size.width / size.height : 16.0 / 9
    }

    /// 영상 가로 960이 1배. nil이면 화면 가로에 맞춘다 (QSK-Q2)
    func resizeWindow(_ scale: Double?) {
        guard !fullScreen else { return }
        let changed = scale == nil ? columns != .detailOnly : fittedWidth
        if scale == nil {
            fittedWidth = fittedWidth || changed  // 직접 숨긴 사이드바는 나중에 다시 보여주지 않는다
            columns = .detailOnly
        } else if fittedWidth {
            columns = .all
        }
        if changed { settled = .now + .seconds(0.4) }
        // 사이드바가 움직인 뒤에 영상 크기를 잰다. 연달아 누르면 마지막 것만 한다
        sizing?.cancel()
        sizing = Task {
            try? await Task.sleep(until: settled, clock: .continuous)
            guard !Task.isCancelled, !fullScreen, let view = videoView, let window = view.window,
                  let screen = window.screen?.visibleFrame else { return }
            let frame = scale.map {
                resized(window: window.frame, video: view.frame.size,
                        target: NSSize(width: 960 * $0, height: 960 * $0 / aspect), screen: screen)
            } ?? fitted(window: window.frame, video: view.frame.size, aspect: aspect, screen: screen)
            window.setFrame(frame, display: true, animate: true)
        }
    }

    // MARK: 키보드

    /// 메뉴 단축키 대신 키 위치로 받는다. 메뉴로는 한글 입력 상태에서 동작하지 않고, 다른 창에서 치는 글자도 가로챈다.
    /// 처리했으면 true
    func press(_ event: NSEvent) -> Bool {
        guard let window = videoView?.window, event.window === window else { return false }
        if let text = window.firstResponder as? NSTextView {
            if event.keyCode == 36, !text.hasMarkedText() {  // Return이면 검색 칸에서 나와 단축키를 다시 쓴다
                window.makeFirstResponder(nil)
                return true
            }
            return false
        }
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) else { return false }
        switch event.keyCode {
        case 126: changeVolume(1)
        case 125: changeVolume(-1)
        case 49, 8, 3, 46, 18, 19, 20, 21, 23:
            if event.isARepeat { return true }
            switch event.keyCode {
            case 49: togglePause()
            case 8: toggleCaptions()
            case 3: window.toggleFullScreen(nil)
            case 46: setMuted(!muted)
            case 18: resizeWindow(1)
            case 19: resizeWindow(1.25)
            case 20: resizeWindow(1.5)
            case 21: resizeWindow(2)
            default: resizeWindow(nil)
            }
        default: return false
        }
        return true
    }

    func toggleCaptions() {
        captionsOn.toggle()
        UserDefaults.standard.set(captionsOn, forKey: "captions")
        engine?.send(["cmd": "captions", "on": captionsOn])
        skipFilling = false
        if !captionsOn {
            caption = ""  // 만들어 둔 자막은 다시 켤 때 쓴다
            captionStatus = ""
            endFilling()
        }
    }

    private func tick(_ time: Double) {
        guard placed, player.currentItem != nil, time.isFinite else { return }
        let text = captionsOn ? captions.text(session: session, at: time) : ""
        if text != caption { caption = text }
        guard Int(time) != lastSecond else { return }
        lastSecond = Int(time)
        engine?.send(["cmd": "pos", "session": session, "t": time])
        captions.forget(before: time - 60, session: session)
        if lastSecond % 60 == 0 { log("재생 \(lastSecond)초, 남은 버퍼 \(ahead ?? 0)초, 멈춤 \(stalls)회") }
    }

    private func log(_ text: String) {
        engine?.send(["cmd": "log", "text": text])
    }
}

// MARK: - 화면

final class PlayerView: NSView {
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(nil) }  // 검색 칸에서 나온다
}

struct VideoView: NSViewRepresentable {
    let model: Model

    func makeNSView(context: Context) -> NSView {
        let view = PlayerView()
        model.videoView = view
        let layer = AVPlayerLayer(player: model.player)
        layer.backgroundColor = .black
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// 글자를 쳐서 국가를 찾는 콤보박스. 팝오버는 다른 창이라 단축키와 부딪히지 않는다
struct CountryPicker: View {
    @ObservedObject var model = Model.shared
    @State private var open = false
    @State private var text = ""
    @State private var marked: String?  // Return을 누르면 고를 국가
    @FocusState private var focused: Bool

    var body: some View {
        Button { open.toggle() } label: {
            HStack {
                Text(model.ownList ? "내 m3u 파일" : model.country.name).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
        }
        .accessibilityLabel("국가")
        .accessibilityValue(model.ownList ? "내 m3u 파일" : model.country.name)
        .popover(isPresented: $open, arrowEdge: .bottom) { list }
    }

    private var list: some View {
        let found = findCountries(text)
        return VStack {
            TextField("국가 검색", text: $text)
                .focused($focused)
                .onSubmit {  // found는 옛 목록일 수 있다
                    let found = findCountries(text)
                    if let country = found.first(where: { $0.id == marked }) ?? found.first { choose(country) }
                }
                .onKeyPress(.downArrow) { move(1, found) }
                .onKeyPress(.upArrow) { move(-1, found) }
            ScrollViewReader { scroll in
                List(found) { country in
                    Button { choose(country) } label: {
                        Text(country.name).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(country.id == marked ? Color.accentColor.opacity(0.3) : .clear)
                }
                .overlay { if found.isEmpty { Text("맞는 국가가 없습니다").foregroundStyle(.secondary) } }
                .onChange(of: marked) { if let marked { scroll.scrollTo(marked) } }
                .onAppear {
                    text = ""
                    marked = model.country.id
                    focused = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {  // 목록이 그려진 뒤
                        if let marked { scroll.scrollTo(marked, anchor: .center) }
                    }
                }
            }
        }
        .padding().frame(width: 240, height: 360)
        .onDisappear {  // 닫히면 채널 검색 칸이 포커스를 받아 단축키가 글자로 들어간다
            DispatchQueue.main.async { model.videoView?.window?.makeFirstResponder(nil) }
        }
        .onChange(of: text) { marked = text.isEmpty ? model.country.id : findCountries(text).first?.id }
    }

    private func move(_ step: Int, _ found: [Country]) -> KeyPress.Result {
        let at = found.firstIndex { $0.id == marked } ?? 0
        if !found.isEmpty { marked = found[min(max(at + step, 0), found.count - 1)].id }
        return .handled
    }

    private func choose(_ country: Country) {
        open = false
        model.choose(country)
    }
}

/// 왼쪽 채널 목록. 1만 개가 넘으면 다시 계산하는 데 0.1초가 걸리므로, 버퍼 숫자처럼 상관없는 것이 바뀔 때는
/// 다시 계산하지 않게 값만 받는다. Model을 관찰하지 않는다 (FMG)
struct ChannelList: View, Equatable {
    let channels: [Channel]
    let search: String
    let selection: Int?
    let favorites: [Channel]
    let showingFavorites: Bool

    var body: some View {
        let shown = search.isEmpty ? channels : channels.filter { $0.name.localizedStandardContains(search) }
        let keys = Set(favorites.map(\.key))
        List(shown, selection: Binding(get: { selection }, set: { Model.shared.pick($0) })) { channel in
            row(channel, favorite: keys.contains(channel.key))
        }
        .overlay {
            if shown.isEmpty, !channels.isEmpty {
                Text("맞는 채널이 없습니다").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ channel: Channel, favorite: Bool) -> some View {
        HStack {
            Text(channel.name)
            Spacer(minLength: 0)
            if favorite, !showingFavorites {
                Image(systemName: "star.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("즐겨찾기")
            }
        }
        .contentShape(Rectangle())  // 이름 옆의 빈 곳에서도 메뉴가 나온다
        .contextMenu {
            Button(favorite ? "즐겨찾기에서 빼기" : "즐겨찾기에 추가") { Model.shared.toggleFavorite(channel) }
        }
    }
}

/// 즐겨찾기 관리 시트 (FMG-Q1). 여기서 행을 눌러도 재생하지 않는다
struct FavoritesView: View {
    let favorites: [Channel]  // Model을 관찰하면 버퍼 숫자가 바뀔 때마다 목록을 다시 계산한다
    @State private var selected: Set<Int> = []
    @State private var ask: Ask?
    @State private var reading = false  // 복원할 파일을 읽는 중
    @Environment(\.dismiss) private var dismiss

    /// 시트 위에 띄우는 확인이나 알림
    private enum Ask {
        case remove(Set<Int>)
        case restore([Channel])
        case failure(String, String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("즐겨찾기 관리").font(.headline)
            List(selection: $selected) {
                ForEach(favorites) { Text($0.name) }
                    .onMove { Model.shared.moveFavorites(from: $0, to: $1) }
            }
            .onDeleteCommand { if !selected.isEmpty { ask = .remove(selected) } }
            .overlay { if favorites.isEmpty { Text("즐겨찾기가 없습니다").foregroundStyle(.secondary) } }
            Text("끌어서 순서를 바꿉니다. Shift나 Command를 누른 채 클릭하면 여러 개를 고릅니다.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("선택 삭제") { ask = .remove(selected) }.disabled(selected.isEmpty)
                Button("모두 삭제") { ask = .remove(Set(favorites.map(\.id))) }.disabled(favorites.isEmpty)
                Spacer()
                Button("백업...") { backUp() }.disabled(favorites.isEmpty)
                Button("복원...") { restore() }
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .disabled(reading)
        .padding().frame(width: 520, height: 440)
        .alert(title, isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { ask in
            switch ask {
            case .remove(let ids):
                Button("삭제", role: .destructive) { change { $0.removeFavorites(ids) } }
                Button("취소", role: .cancel) {}
            case .restore(let list):
                if favorites.isEmpty {
                    Button("복원") { change { $0.restoreFavorites(list, replacing: true) } }
                } else {
                    Button("합치기") { change { $0.restoreFavorites(list, replacing: false) } }
                    Button("바꾸기", role: .destructive) { change { $0.restoreFavorites(list, replacing: true) } }
                }
                Button("취소", role: .cancel) {}
            case .failure:
                Button("확인") {}
            }
        } message: { ask in
            switch ask {
            case .remove: Text("되돌릴 수 없습니다. 필요하면 먼저 백업하세요.")
            case .restore(let list):
                let counts = "파일에 채널 \(list.count)개가 있고, 그중 새 채널은 \(merged(favorites, list).count - favorites.count)개입니다."
                Text(favorites.isEmpty ? counts : counts + "\n합치기는 새 채널만 맨 뒤에 넣고, 바꾸기는 지금 즐겨찾기 \(favorites.count)개를 지우고 파일의 것을 넣습니다.")
            case .failure(_, let reason): Text(reason)
            }
        }
    }

    private var title: String {
        switch ask {
        case .remove(let ids): "채널 \(ids.count)개를 즐겨찾기에서 지울까요?"
        case .restore: "즐겨찾기를 복원할까요?"
        case .failure(let title, _): title
        case nil: ""
        }
    }

    /// 지운 id를 나중에 넣은 채널이 다시 쓸 수 있으므로 선택을 비운다
    private func change(_ action: (Model) -> Void) {
        action(Model.shared)
        selected = []
    }

    /// 파일 창을 이 시트에 붙인다. 따로 띄우면 고르는 동안 시트를 닫을 수 있다
    private func present(_ panel: NSSavePanel, _ done: @escaping (URL) -> Void) {
        guard let sheet = Model.shared.videoView?.window?.attachedSheet else { return }
        panel.beginSheetModal(for: sheet) { response in
            if response == .OK, let url = panel.url { done(url) }
        }
    }

    private func backUp() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u")].compactMap { $0 }
        let day = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        panel.nameFieldStringValue = "my_splayer-favorites-\(day).m3u"
        present(panel) { url in
            do {
                try Data(backupText(favorites).utf8).write(to: url, options: .atomic)
            } catch {
                ask = .failure("백업하지 못했습니다", error.localizedDescription)
            }
        }
    }

    private func restore() {
        present(Model.shared.playlistPanel()) { url in
            reading = true
            Task {
                do {  // 수십 MB인 목록은 읽는 데 몇 초가 걸린다. 그동안 화면과 자막이 멈추지 않게 한다
                    ask = .restore(try await Task.detached { try readBackup(Data(contentsOf: url)) }.value)
                } catch {
                    ask = .failure("복원하지 못했습니다", error.localizedDescription)
                }
                reading = false
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model = Model.shared

    var body: some View {
        NavigationSplitView(columnVisibility: $model.columns) {
            ChannelList(channels: model.channels, search: model.search, selection: model.selection,
                        favorites: model.favorites, showingFavorites: model.showingFavorites)
                .equatable()
                .overlay { if model.channels.isEmpty { openPrompt } }  // 안내만 바뀔 때가 있어 목록 밖에 둔다
                .safeAreaInset(edge: .top) {
                    HStack {
                        Toggle("즐겨찾기", systemImage: model.showingFavorites ? "star.fill" : "star",
                               isOn: Binding(get: { model.showingFavorites }, set: { model.showFavorites($0) }))
                            .toggleStyle(.button).labelStyle(.iconOnly).help("즐겨찾기")
                        if model.showingFavorites {
                            Button("즐겨찾기 관리", systemImage: "list.bullet") { model.managing = true }
                                .labelStyle(.iconOnly).help("즐겨찾기 관리")
                        }
                        CountryPicker()
                    }.padding(.horizontal, 10)
                }
                .searchable(text: $model.search, placement: .sidebar, prompt: "채널 검색")
                .navigationSplitViewColumnWidth(min: 160, ideal: 200)
        } detail: {
            video
        }
        .frame(minWidth: 640, minHeight: 360)
        .sheet(isPresented: $model.managing) { FavoritesView(favorites: model.favorites) }
        .toolbar { ToolbarItemGroup(placement: .primaryAction) { controls } }
        .toolbar(model.fullScreen ? .hidden : .automatic, for: .windowToolbar)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            model.fullScreen = true
            model.columns = .detailOnly
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            model.fullScreen = false
            model.columns = .all
        }
    }

    private var openPrompt: some View {
        VStack(spacing: 12) {
            Text(model.listNotice)
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("채널 목록 새로 받기") { model.loadCountry() }
            Button("m3u 파일 열기") { model.choosePlaylist() }
        }.padding()
    }

    private var video: some View {
        GeometryReader { area in
            ZStack(alignment: .bottom) {
                VideoView(model: model)
                indicators
                let message = model.status.isEmpty ? model.filling : model.status
                if !message.isEmpty {
                    Text(message).font(.title3).boxed().padding()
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

    /// 영상 왼쪽 위. 있는 것만 위에서부터 쌓는다
    private var indicators: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.paused {
                Image(systemName: "pause.fill").font(.largeTitle).accessibilityLabel("일시정지됨").boxed()
            } else if model.started {
                Label("재생 중", systemImage: "play.fill").font(.title2).boxed()
            }
            if !model.notice.isEmpty {
                Text(model.notice).font(.title2).boxed()
            } else if model.muted {
                Image(systemName: "speaker.slash.fill").font(.title2).accessibilityLabel("음소거").boxed()
            }
            if !model.captionStatus.isEmpty { Text(model.captionStatus).font(.callout).boxed() }
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)  // 영상을 눌러 검색 칸에서 나올 수 있게
    }

    /// 제목 줄의 오른쪽
    @ViewBuilder private var controls: some View {
        if let ahead = model.ahead { Text("버퍼 \(ahead)초").monospacedDigit().padding(.leading, 8) }
        let play = model.waiting || model.ahead == nil  // 아이콘은 누르면 할 일이다
        Button(play ? "재생" : "일시정지", systemImage: play ? "play.fill" : "pause.fill") { model.togglePause() }
            .help(play ? "재생 (Space)" : "일시정지 (Space)").disabled(model.ahead == nil)
        // Toggle은 켜도 바탕만 조금 바뀌어 구별되지 않는다 (FMG)
        Button { model.toggleCaptions() } label: {
            Label("자막", systemImage: model.captionsOn ? "captions.bubble.fill" : "captions.bubble")
                .foregroundStyle(model.captionsOn ? Color.accentColor : .primary)
        }
        .accessibilityValue(model.captionsOn ? "켜짐" : "꺼짐")
        .help(model.captionsOn ? "자막 끄기 (C)" : "자막 켜기 (C)")
    }
}

extension View {
    /// 영상 위의 글자나 아이콘에 어두운 바탕을 깐다
    func boxed() -> some View {
        foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct SettingsView: View {
    @AppStorage("buffer") private var buffer = Model.defaultBuffer

    var body: some View {
        Form {
            Slider(value: $buffer, in: 10...90, step: 5) { Text("자막 버퍼 \(Int(buffer))초").monospacedDigit() }
            Text("자막을 켰을 때 재생 전에 모으는 길이입니다. 길수록 자막이 여유 있게 준비되지만 시작이 늦습니다. 90초면 1분 넘게 기다릴 수 있습니다. 자막을 끄면 이 값과 상관없이 바로 시작합니다. 다음에 채널을 열 때부터 적용됩니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 420)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { Model.shared.press(event) } ? nil : event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// 버전과 저작권은 Info.plist에서 나온다. .version을 비우지 않으면 버전이 두 번 나온다
func showAbout() {
    var options: [NSApplication.AboutPanelOptionKey: Any] = [.version: ""]
    if let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "txt"),
       let text = try? String(contentsOf: url, encoding: .utf8) {
        options[.credits] = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.textColor,
        ])
    }
    NSApp.orderFrontStandardAboutPanel(options: options)
}

struct SplayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = Model.shared
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    var body: some Scene {
        Window("my_splayer", id: "main") { ContentView() }
            .defaultSize(width: 1100, height: 600)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("m3u 파일 열기...") { model.choosePlaylist() }.keyboardShortcut("o")
                    Button("채널 목록 새로 받기") { model.loadCountry() }
                    Button("채널 검색") { model.focusSearch() }.keyboardShortcut("f")
                    Divider()
                    Button("즐겨찾기 관리...") { model.managing = true }
                }
                CommandGroup(replacing: .appInfo) { Button("About my_splayer") { showAbout() } }
                CommandGroup(replacing: .help) { Button("my_splayer \(version) 정보와 라이선스") { showAbout() } }
                CommandMenu("재생") {
                    // 수식키 없는 키는 Model.press가 받는다
                    Button(model.waiting ? "재생 (Space)" : "일시정지 (Space)") { model.togglePause() }
                    Button(model.captionsOn ? "자막 끄기 (C)" : "자막 켜기 (C)") { model.toggleCaptions() }
                    Divider()
                    Button("볼륨 올리기 (위 화살표)") { model.changeVolume(1) }
                    Button("볼륨 내리기 (아래 화살표)") { model.changeVolume(-1) }
                    Button(model.muted ? "음소거 해제 (M)" : "음소거 (M)") { model.setMuted(!model.muted) }
                    Divider()
                    Button("1배 (1)") { model.resizeWindow(1) }
                    Button("1.25배 (2)") { model.resizeWindow(1.25) }
                    Button("1.5배 (3)") { model.resizeWindow(1.5) }
                    Button("2배 (4)") { model.resizeWindow(2) }
                    Button("화면 가로에 맞추기 (5)") { model.resizeWindow(nil) }
                    Button("전체 화면 (F)") { model.videoView?.window?.toggleFullScreen(nil) }
                    Divider()
                    Button("다시 연결") { model.open() }.keyboardShortcut("r").disabled(model.current == nil)
                    Button("재생 중단") { model.stop() }.keyboardShortcut(".").disabled(model.current == nil)
                }
            }
        Settings { SettingsView() }
    }
}

// MARK: - 자체 검증 (--self-check)

@MainActor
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
    #EXTVLCOPT:http-referrer=http://example.com/?a=b
    #EXTVLCOPT:http-user-agent=A\u{1}B
    https://example.com/3.m3u8
    https://example.com/4.m3u8
    """
    precondition(parsePlaylist(stations).map(\.referrer) == ["", "", "http://example.com/?a=b", ""])
    precondition(parsePlaylist(stations).allSatisfy { $0.agent.isEmpty })  // 제어 문자가 있으면 버린다
    let missing = "#EXTINF:-1,A\n#EXTVLCOPT:http-referrer=https://example.com/\n#EXTVLCOPT:http-user-agent=X\n"
        + "#EXTINF:-1,B\nhttps://example.com/b.m3u8"  // A에 주소가 없다
    precondition(parsePlaylist(missing).map { [$0.name, $0.referrer, $0.agent] } == [["B", "", ""]])
    precondition(parsePlaylist(stations).map(\.name) == ["춘천MBC (480p) [Not 24/7]", "MBC충북", "TV HLAN-DTV", "example.com"])
    precondition(parsePlaylist("https://example.com/a\u{0}b\nhttps://example.com/ok").map(\.url) == ["https://example.com/ok"])

    // 즐겨찾기 (FAV): 쓰고 읽어도 같고, 잘못된 항목만 빠진다
    let channels = parsePlaylist(stations + "\n#EXTINF:-1 a=\"1,2\",쉼표, \"따옴표\"\n#EXTVLCOPT:http-user-agent=A/1 (x=y)\nhttps://example.com/5")
    precondition(channels.count == 5 && channels[4].agent == "A/1 (x=y)" && channels[4].name == "쉼표, \"따옴표\"")
    precondition(parsePlaylist(playlistText(channels)) == channels)
    let broken = [channels[0], Channel(id: 9, name: "나쁜 주소", url: "file:///etc/passwd", referrer: "x"), channels[2], channels[3]]
    precondition(parsePlaylist(playlistText(broken)).map(\.key) == [0, 2, 3].map { channels[$0].key })
    // 이름이 없으면 호스트가 이름이 되는데, 디코딩된 줄바꿈이 저장할 때 새 항목을 만들면 안 된다
    precondition(parsePlaylist("https://a%0Ahttps%3A%2F%2Fb.example.com/x\nhttps://a%E2%80%A8b/x\nhttps://example.com/ok").map(\.name) == ["example.com"])
    precondition(parsePlaylist("HTTPS://Example.com/A?b=C").map(\.url) == ["https://Example.com/A?b=C"])  // ffmpeg는 대문자 스킴을 모른다
    // KBS: TV와 지역 1TV만, 잘못된 항목만 빼고 읽는다
    let kbs = parseKBS(#"""
    {"channel": [
      {"channel_master": [
        {"channel_type": "TV", "channel_code": "11", "title": "1TV", "item": []},
        {"channel_type": "TV", "channel_code": "81", "title": "KBS NEWS 24"},
        {"channel_type": "TV", "channel_code": "12"},
        {"channel_type": "TV", "channel_code": 13, "title": "숫자 코드"},
        {"channel_type": "TV", "channel_code": "../x", "title": "나쁜 코드"},
        {"channel_type": "TV", "channel_code": "14\n", "title": "나쁜 코드"},
        {"channel_type": "TV", "channel_code": "", "title": "빈 코드"},
        {"channel_type": "TV", "channel_code": "15", "title": " \u2028 "},
        "글자", null
      ]},
      {"channel_master": [{"channel_type": "TV", "channel_code": "nvod1", "title": "쌈\n\u2028https://example.com/x\u2029\u0085, 마이웨이"}]},
      {"channel_master": [{"channel_type": "RADIO", "channel_code": "21", "title": "1라디오"}]},
      {"channel_master": [
        {"channel_type": "COUNTRY", "channel_code": "10_11", "title": "부산1TV"},
        {"channel_type": "COUNTRY", "channel_code": "10_21", "title": "부산1라디오"}
      ]},
      {"channel_master": [{"channel_type": "DMB", "channel_code": "51", "title": "DMB STAR"}]},
      {"channel_master": "글자"}, 1
    ]}
    """#)
    precondition(kbs.map(\.name) == ["KBS 1TV", "KBS NEWS 24", "KBS 쌈https://example.com/x, 마이웨이", "KBS 부산1TV"], "\(kbs)")
    precondition(kbs[3].url == "https://cfpwwwapi.kbs.co.kr/api/v1/landing/live/channel_code/10_11")
    precondition(["", "<html>", "[]", "{}", #"{"channel": {}}"#].allSatisfy { parseKBS($0).isEmpty })
    let joined = numbered(kbs + channels)
    precondition(joined.map(\.id) == Array(0..<9) && joined.map(\.key) == (kbs + channels).map(\.key))
    precondition(parsePlaylist(playlistText(joined)) == joined)

    let composed = Channel(id: 0, name: "가", url: "https://example.com/\u{AC00}")
    let decomposed = Channel(id: 0, name: "가", url: "https://example.com/\u{1100}\u{1161}")  // 화면에는 같아도 다른 주소다
    precondition(toggled(toggled([], composed), decomposed).count == 2)
    precondition(composed != decomposed)  // 같다고 하면 채널 목록이 갱신되지 않는다
    let a = Channel(id: 7, name: "가", url: "https://example.com/a"), renamed = Channel(id: 8, name: "나", url: a.url)
    let withReferrer = Channel(id: 7, name: "가", url: a.url, referrer: "r"), withAgent = Channel(id: 7, name: "가", url: a.url, agent: "r")
    let three = [a, withReferrer, withAgent].reduce([]) { toggled($0, $1) }
    precondition(three.map(\.id) == [0, 1, 2] && three.map(\.key) == [a, withReferrer, withAgent].map(\.key))  // 헤더가 다르면 따로
    precondition(toggled(three, renamed) == [three[1], three[2]])  // 이름만 다르면 같은 채널이다. 남은 것의 id는 그대로
    precondition(toggled(toggled(three, withReferrer), withReferrer).map(\.id) == [0, 2, 3])

    // 백업과 복원 (FMG)
    let moved = [channels[3], channels[0], channels[4], channels[2], channels[1]]
    let backup = parsePlaylist(backupText(moved))
    precondition(backupText(moved).hasPrefix("#EXTM3U\n") && backup.map(\.name) == moved.map(\.name) && backup.map(\.key) == moved.map(\.key))
    let b = Channel(id: 0, name: "b", url: "https://example.com/b"), c = Channel(id: 7, name: "c", url: "https://example.com/c")
    let both = [three[2], three[0]]  // id가 2, 0인 채널
    let combined = merged(both, [b, renamed, c, b])  // 새 것, 이름만 다른 것, 새 것, 파일 안의 중복
    precondition(Array(combined.prefix(2)) == both && combined.map(\.id) == [2, 0, 3, 4] && combined.map(\.name) == ["가", "가", "b", "c"])
    precondition(merged([], [renamed, c, c, b]).map(\.name) == ["나", "c", "b"])
    precondition(isStream("#EXTM3U\r\n#EXT-X-VERSION:3\r\n#EXT-X-TARGETDURATION:6\r\n#EXTINF:6,\r\nhttps://example.com/1.ts"))
    precondition(isStream("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nhttps://example.com/1.m3u8"))
    precondition(["TARGETDURATION:6", "STREAM-INF:BANDWIDTH=1"].allSatisfy { isStream("\u{FEFF}#EXT-X-\($0)\nhttps://example.com/1") })
    precondition(!isStream(backupText(moved)) && !isStream("#EXTM3U\n#EXTINF:-1,#EXT-X-STREAM-INF\nhttps://example.com/1"))
    let korean = Data("#EXTINF:-1,".utf8) + Data([0xBC, 0xAD, 0xBF, 0xEF]) + Data("\nhttps://example.com/1".utf8)  // CP949로 쓴 "서울"
    for data in [korean, Data("#EXTM3U\n".utf8), Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\nhttps://example.com/1.ts".utf8), Data("http://:80/a".utf8)] {
        precondition((try? readBackup(data)) == nil)
    }
    precondition((try! readBackup(Data((backupText(moved) + backupText([moved[0]])).utf8))).map(\.key) == moved.map(\.key))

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
        precondition(last.count == 4)
        try! Data(#"{"channel": [{"channel_master": [{"channel_type": "TV", "channel_code": "11", "title": "1TV"}]}]}"#.utf8).write(to: saved)
        let lastKBS = await fetchList(refused, saved: saved, parse: parseKBS)
        precondition(lastKBS.map(\.name) == ["KBS 1TV"])
        try? FileManager.default.removeItem(at: saved)
        done.signal()
    }
    done.wait()

    precondition(countries.count == 195 && countries.prefix(2).map(\.id) == ["ALL", "INT"] && Set(countries.map(\.id)).count == 195)
    precondition(["all", "전체"].allSatisfy { findCountries($0).first?.id == "ALL" })
    precondition(listAddress("ALL") == "https://iptv-org.github.io/iptv/index.m3u" && listAddress("KR").hasSuffix("/countries/kr.m3u"))
    precondition(Set(countries.map(\.id).filter(hasKBS)) == ["ALL", "KR"])
    precondition(["일본", " japan ", "jp"].allSatisfy { findCountries($0).map(\.id) == ["JP"] })
    precondition(findCountries("일").first?.id == "JP" && findCountries("일").contains { $0.id == "DE" })
    precondition(["us", "de"].allSatisfy { findCountries($0).first?.id == $0.uppercased() })
    precondition(findCountries("uk").first?.name == "영국" && findCountries("Cote").first?.id == "CI")
    precondition(findCountries("없는 나라").isEmpty)
    precondition(findCountries("").count == 195)

    let screen = NSRect(x: 0, y: 0, width: 1728, height: 1084)
    let window = NSRect(x: 300, y: 200, width: 1100, height: 600), video = NSSize(width: 900, height: 520)
    let one = resized(window: window, video: video, target: NSSize(width: 960, height: 540), screen: screen)
    precondition(one == NSRect(x: 300, y: 180, width: 1160, height: 620), "\(one)")
    let two = resized(window: window, video: video, target: NSSize(width: 1920, height: 1080), screen: screen)
    precondition(two.width == 1728 && two.height == 940 && screen.contains(two), "\(two)")  // 화면에 맞게 줄어든다
    let wide = fitted(window: window, video: video, aspect: 16.0 / 9, screen: screen)
    precondition(wide.width == 1728 && wide.height == 1052 && screen.contains(wide), "\(wide)")
    let flat = NSRect(x: 0, y: 0, width: 2560, height: 1440)
    precondition(fitted(window: window, video: video, aspect: 16.0 / 9, screen: flat) == flat)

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
    // 설치할 때도 도는 검증이라, 바쁜 Mac에서 늦게 실행되어도 틀리지 않게 한다
    let timer = HideTimer()
    var hidden: [String] = []
    func wait(_ seconds: Double, until done: () -> Bool) {
        let end = Date(timeIntervalSinceNow: seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    }
    timer.start(0.05) { hidden.append("a") }
    wait(10) { !hidden.isEmpty }
    precondition(hidden == ["a"])
    let again = Date()
    timer.start(0.05) { hidden.append("b") }
    timer.start(0.4) { hidden.append("c") }
    wait(10) { hidden.count > 1 }
    precondition(hidden == ["a", "c"] && Date().timeIntervalSince(again) > 0.3, "\(hidden)")  // 앞의 타이머가 끄지 않는다
    timer.start(0.05) { hidden.append("d") }
    timer.finish()
    precondition(hidden == ["a", "c", "d"])  // 바로 끈다
    wait(0.3) { false }
    precondition(hidden.count == 3)
    print("self-check: OK")
}

if CommandLine.arguments.contains("--self-check") {
    MainActor.assumeIsolated { selfCheck() }
} else {
    signal(SIGPIPE, SIG_IGN)  // 엔진이 먼저 끝나도 앱은 죽지 않게
    SplayerApp.main()
}
