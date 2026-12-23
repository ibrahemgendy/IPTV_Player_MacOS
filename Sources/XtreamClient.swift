import Foundation

struct Account: Codable, Equatable {
    var server: String
    var username: String
    var password: String

    /// Accepts "host:port", a full URL, or a pasted get.php / player_api.php link.
    static func make(server input: String, username: String, password: String) -> Account? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var c = URLComponents(string: text), let host = c.host, !host.isEmpty,
              ["http", "https"].contains(c.scheme?.lowercased() ?? "") else { return nil }
        let query = c.queryItems ?? []
        func fromLink(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
        var user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        var pass = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty { user = fromLink("username") }
        if pass.isEmpty { pass = fromLink("password") }
        guard !user.isEmpty, !pass.isEmpty else { return nil }
        c.query = nil; c.fragment = nil; c.user = nil; c.password = nil
        if c.path.hasSuffix(".php") { c.path = (c.path as NSString).deletingLastPathComponent }
        while c.path.hasSuffix("/") { c.path.removeLast() }
        guard let clean = c.string else { return nil }
        return Account(server: clean, username: user, password: pass)
    }
}

enum XtreamError: LocalizedError {
    case badLogin, inactive(String), http(Int), notXtream, network(String), busy(until: Date), blocked(Int)
    var errorDescription: String? {
        switch self {
        case .badLogin: return "The server didn't accept that username and password."
        case .inactive(let s): return "This account isn't active (status: \(s))."
        case .http(let c): return "The server replied with an error (\(c))."
        case .notXtream: return "The server replied, but not in the Xtream Codes format this player uses. Check the URL and port."
        case .network(let m): return m
        case .blocked(let c): return "Your provider's server is blocking this connection. It sent a web page instead of your library (\(c)). Trying again won't help until the block is lifted."
        case .busy(let t): return "Your provider is limiting requests right now. The app will try again at \(t.formatted(date: .omitted, time: .shortened))."
        }
    }
}

struct ServerInfo: Codable {
    var formats: [String] = ["m3u8", "ts"]
    var maxConnections: Int?
    var expires: Date?
}

// Providers mix strings and numbers freely, so values are read leniently.
private func str(_ v: Any?) -> String? {
    switch v {
    case let s as String: return s.isEmpty ? nil : s
    case let n as NSNumber: return n.stringValue
    case let a as [Any]: return str(a.first)
    default: return nil
    }
}
private func int(_ v: Any?) -> Int? { str(v).flatMap { Int($0) ?? Double($0).flatMap { Int(exactly: $0.rounded()) } } }
private func dbl(_ v: Any?) -> Double? { str(v).flatMap(Double.init) }
private func rows(_ v: Any?) -> [[String: Any]] {
    if let a = v as? [[String: Any]] { return a }
    if let a = v as? [Any] { return a.compactMap { $0 as? [String: Any] } }
    if let d = v as? [String: Any] { return d.values.compactMap { $0 as? [String: Any] } }
    return []
}

/// Spaces requests out, and stops them completely for a while when the provider says there were too many.
actor RequestGate {
    private var next = Date.distantPast
    private var blockedUntil = Date.distantPast
    private var strikes = 0
    private(set) var gap: Double       // seconds between requests; grows each time the provider objects
    private var smooth = 0

    init(gap: Double) { self.gap = min(12, max(1, gap)) }

    func wait() async throws {
        if blockedUntil > Date() { throw XtreamError.busy(until: blockedUntil) }
        let turn = max(Date(), next)
        next = turn.addingTimeInterval(gap)
        let delay = turn.timeIntervalSinceNow
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if blockedUntil > Date() { throw XtreamError.busy(until: blockedUntil) }
    }
    func limited(retryAfter: Double?) -> Date {
        if blockedUntil > Date() { return blockedUntil }
        strikes += 1
        gap = min(12, max(3, gap * 2)); smooth = 0
        let pause = retryAfter.map { min(3600, max(1, $0)) } ?? min(900, 60 * pow(2, Double(strikes - 1)))
        blockedUntil = Date().addingTimeInterval(pause)
        return blockedUntil
    }
    func succeeded() {
        strikes = 0; smooth += 1
        if smooth >= 20 { smooth = 0; gap = max(1, gap * 0.8) }     // ease off again after a good run
    }
}

final class XtreamClient: Sendable {
    let account: Account
    private let session: URLSession
    private let gate: RequestGate

    init(_ account: Account, pace: Double = 1) {
        self.account = account
        gate = RequestGate(gap: pace)
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 45
        c.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: c)
    }

    private func call(_ action: String?, _ extra: [String: String] = [:]) async throws -> Any {
        guard var c = URLComponents(string: account.server + "/player_api.php") else { throw XtreamError.notXtream }
        var q = [URLQueryItem(name: "username", value: account.username),
                 URLQueryItem(name: "password", value: account.password)]
        if let action { q.append(URLQueryItem(name: "action", value: action)) }
        q += extra.map { URLQueryItem(name: $0.key, value: $0.value) }
        c.queryItems = q
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = c.url else { throw XtreamError.notXtream }
        try await gate.wait()
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(from: url) }
        catch let e as URLError where e.code == .cancelled { throw CancellationError() }
        catch let e as URLError { throw XtreamError.network(e.localizedDescription) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200..<300).contains(code), let h = response as? HTTPURLResponse, Self.isWebPage(data) {
            saveRefusal(h, data)
            throw XtreamError.blocked(code)     // a block page, not an answer from the IPTV server
        }
        if code == 401 || code == 403 { throw XtreamError.badLogin }
        if code == 429 {
            let after = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            throw XtreamError.busy(until: await gate.limited(retryAfter: after))
        }
        guard (200..<300).contains(code) else { throw XtreamError.http(code) }
        guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { throw XtreamError.notXtream }
        await gate.succeeded()
        return json
    }

    private static func isWebPage(_ d: Data) -> Bool {
        let start = String(decoding: d.prefix(600), as: UTF8.self).lowercased()
        return start.contains("<!doctype html") || start.contains("<html")
    }
    static var refusalFile: URL { UserData.folder.appendingPathComponent("last-refusal.txt") }
    /// Keeps the last block page so its reason can be read. The login and cookies are left out.
    private func saveRefusal(_ h: HTTPURLResponse, _ data: Data) {
        var text = "\(Date())\nstatus \(h.statusCode)\n"
        for (k, v) in h.allHeaderFields { text += "\(k): \("\(k)".lowercased() == "set-cookie" ? "(left out)" : "\(v)")\n" }
        text += "\n" + String(decoding: data.prefix(100_000), as: UTF8.self)
        for secret in [account.username, account.password] {
            // Each character may appear as itself, percent-encoded or as an HTML entity.
            let pattern = secret.map { ch -> String in
                let plain = NSRegularExpression.escapedPattern(for: String(ch))
                let percent = String(ch).utf8.map { String(format: "%%%02X", $0) }.joined()
                let entity = ch.unicodeScalars.map { "&#0*\($0.value);|&#x0*\(String($0.value, radix: 16));" }.joined(separator: "|")
                let named = ["&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", " ": "\\+", "/": "\\\\/"][String(ch)].map { "|" + $0 } ?? ""
                return "(?:\(plain)|\(percent)|\(entity)\(named))"
            }.joined()
            if !pattern.isEmpty { text = text.replacingOccurrences(of: pattern, with: "(login)", options: [.regularExpression, .caseInsensitive]) }
        }
        try? FileManager.default.createDirectory(at: UserData.folder, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: Self.refusalFile, options: .atomic)
    }

    /// Seconds currently kept between requests.
    var pace: Double { get async { await gate.gap } }

    func login() async throws -> ServerInfo {
        guard let root = try await call(nil) as? [String: Any],
              let user = root["user_info"] as? [String: Any] else { throw XtreamError.notXtream }
        if int(user["auth"]) == 0 { throw XtreamError.badLogin }
        if let status = str(user["status"]), !["active", "trial"].contains(status.lowercased()) {
            throw XtreamError.inactive(status)
        }
        var info = ServerInfo()
        if let f = user["allowed_output_formats"] as? [String], !f.isEmpty { info.formats = f }
        info.maxConnections = int(user["max_connections"])
        info.expires = dbl(user["exp_date"]).map { Date(timeIntervalSince1970: $0) }
        return info
    }

    func categories(_ action: String) async throws -> [Category] {
        rows(try await call(action)).compactMap { r in
            str(r["category_id"]).map { Category(id: $0, name: str(r["category_name"]) ?? "Other") }
        }
    }

    func channels() async throws -> [Channel] {
        rows(try await call("get_live_streams")).compactMap { r in
            int(r["stream_id"]).map {
                Channel(id: $0, name: str(r["name"]) ?? "Channel \($0)", icon: str(r["stream_icon"]),
                        categoryID: str(r["category_id"]) ?? "")
            }
        }
    }

    func movies() async throws -> [Movie] {
        rows(try await call("get_vod_streams")).compactMap { r in
            int(r["stream_id"]).map {
                Movie(id: $0, name: str(r["name"]) ?? "Movie \($0)", icon: str(r["stream_icon"]),
                      categoryID: str(r["category_id"]) ?? "", ext: str(r["container_extension"]) ?? "mp4",
                      rating: dbl(r["rating"]))
            }
        }
    }

    func series() async throws -> [Series] {
        rows(try await call("get_series")).compactMap { r in
            int(r["series_id"]).map {
                Series(id: $0, name: str(r["name"]) ?? "Series \($0)", icon: str(r["cover"]),
                       categoryID: str(r["category_id"]) ?? "", plot: str(r["plot"]), rating: dbl(r["rating"]))
            }
        }
    }

    private func titleInfo(_ i: [String: Any]) -> TitleInfo {
        TitleInfo(plot: str(i["plot"]) ?? str(i["description"]), genre: str(i["genre"]), cast: str(i["cast"]),
                  director: str(i["director"]), released: str(i["releasedate"]) ?? str(i["releaseDate"]),
                  duration: str(i["duration"]), backdrop: str(i["backdrop_path"]))
    }

    func movieInfo(_ id: Int) async throws -> TitleInfo {
        let root = try await call("get_vod_info", ["vod_id": "\(id)"]) as? [String: Any]
        return titleInfo(root?["info"] as? [String: Any] ?? [:])
    }

    func seriesInfo(_ id: Int) async throws -> (TitleInfo, [Episode]) {
        let root = try await call("get_series_info", ["series_id": "\(id)"]) as? [String: Any] ?? [:]
        var groups: [(Int, [[String: Any]])] = []
        if let d = root["episodes"] as? [String: Any] {
            groups = d.map { (Int($0.key) ?? 0, rows($0.value)) }
        } else if let a = root["episodes"] as? [Any] {
            groups = a.enumerated().map { ($0.offset + 1, rows($0.element)) }
        }
        let episodes = groups.flatMap { season, list in
            list.compactMap { r -> Episode? in
                guard let id = int(r["id"]) else { return nil }
                let i = r["info"] as? [String: Any] ?? [:]
                let n = int(r["episode_num"]) ?? 0
                return Episode(id: id, season: int(r["season"]) ?? season, number: n,
                               title: str(r["title"]) ?? "Episode \(n)", ext: str(r["container_extension"]) ?? "mp4",
                               plot: str(i["plot"]), image: str(i["movie_image"]), duration: str(i["duration"]))
            }
        }.sorted { ($0.season, $0.number) < ($1.season, $1.number) }
        return (titleInfo(root["info"] as? [String: Any] ?? [:]), episodes)
    }

    func guide(channel id: Int) async throws -> [Programme] {
        let root = try await call("get_short_epg", ["stream_id": "\(id)", "limit": "6"]) as? [String: Any]
        func text(_ v: Any?) -> String {
            guard let s = str(v) else { return "" }
            return Data(base64Encoded: s).flatMap { String(data: $0, encoding: .utf8) } ?? s
        }
        return rows(root?["epg_listings"]).compactMap { r in
            guard let a = dbl(r["start_timestamp"]), let b = dbl(r["stop_timestamp"]) else { return nil }
            return Programme(title: text(r["title"]), detail: text(r["description"]),
                             start: Date(timeIntervalSince1970: a), end: Date(timeIntervalSince1970: b))
        }.sorted { $0.start < $1.start }
    }

    func streamURL(_ item: PlayItem, liveFormat: String) -> URL? {
        var allowed = CharacterSet.urlPathAllowed; allowed.remove(charactersIn: "/;?")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        let folder = item.kind == .live ? "live" : item.kind == .movie ? "movie" : "series"
        let ext = item.kind == .live ? liveFormat : item.ext
        return URL(string: "\(account.server)/\(folder)/\(enc(account.username))/\(enc(account.password))/\(item.streamID).\(enc(ext))")
    }
}
