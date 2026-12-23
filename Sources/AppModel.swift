import Foundation

@MainActor final class AppModel: ObservableObject {
    @Published var account: Account?
    @Published var info = ServerInfo()
    @Published var loading = false
    @Published var error: String?

    @Published var liveCategories: [Category] = []
    @Published var movieCategories: [Category] = []
    @Published var seriesCategories: [Category] = []
    @Published var channels: [Channel] = []
    @Published var movies: [Movie] = []
    @Published var series: [Series] = []
    @Published var guide: [Int: [Programme]] = [:]
    @Published private(set) var data = UserData()
    // The library without hidden categories; kept ready because the full lists can be very long.
    @Published private(set) var visibleChannels: [Channel] = []
    @Published private(set) var visibleMovies: [Movie] = []
    @Published private(set) var visibleSeries: [Series] = []

    private(set) var client: XtreamClient?
    private var guideFetched: [Int: Date] = [:]     // when each channel is due again
    private var wanted: [Int] = []
    private var guideWorker: Task<Void, Never>?

    private enum Part: String, CaseIterable { case liveCategories, movieCategories, seriesCategories, channels, movies, series }
    private var missing = Set(Part.allCases)
    private var complete = Date.distantPast
    private var signedIn: Date?
    private var retryTask: Task<Void, Never>?
    private var retries = 0
    static let cacheLife: TimeInterval = 12 * 3600

    /// Opens with the saved library. The server is only asked again if that copy is old.
    func restore() async {
        guard account == nil, let a = await Task.detached(operation: { Keychain.load() }).value, account == nil else { return }
        if await !open(a) { await resume(a) }
    }

    /// Returns true when a recent saved library was available.
    func open(_ a: Account) async -> Bool {
        account = a; data = .load(for: a)
        let saved = await LibraryCache.load(for: a)
        guard account == a else { return false }
        if client?.account != a { client = XtreamClient(a, pace: saved?.pace ?? 1) }
        guard let c = saved else { return false }
        info = c.info; complete = c.date; signedIn = c.signedIn
        (liveCategories, movieCategories, seriesCategories) = (c.liveCategories, c.movieCategories, c.seriesCategories)
        (channels, movies, series) = (c.channels, c.movies, c.series)
        refreshVisible()
        let fresh = Date().timeIntervalSince(c.date) < Self.cacheLife
        if fresh { missing = [] }
        else if let done = c.loaded, let s = c.signedIn, Date().timeIntervalSince(s) < Self.cacheLife { missing.subtract(done.compactMap(Part.init)) }
        return fresh
    }

    private func use(_ a: Account) {
        if client?.account != a { client = XtreamClient(a) }    // keeping the client keeps its request limits
        if account != a { account = a; data = .load(for: a) }
    }

    /// Carries on with whatever is still missing. Signs in again only if that hasn't worked lately: every request counts.
    private func resume(_ a: Account) async {
        if let s = signedIn, Date().timeIntervalSince(s) < Self.cacheLife { use(a); await fetchMissing() }
        else { await connect(a, remember: false) }
    }

    @discardableResult func connect(_ a: Account, remember: Bool) async -> Bool {
        retryTask?.cancel(); retryTask = nil
        loading = true; error = nil
        defer { loading = false }
        let c = client?.account == a ? client! : XtreamClient(a)
        do {
            info = try await c.login()
        } catch {
            self.error = error.localizedDescription
            if !remember { client = c; use(a); retryLater(error) }  // keep the saved login
            return false
        }
        client = c; use(a); signedIn = Date()
        if remember { missing = Set(Part.allCases) }
        if remember, !Keychain.save(a) { error = "Signed in, but the login couldn't be saved to your Keychain." }
        await fetchMissing()
        return true
    }

    func retry() async { if let a = account { retries = 0; retryTask?.cancel(); retryTask = nil; await resume(a) } }
    func reload() async { missing = Set(Part.allCases); retries = 0; await fetchMissing() }

    /// Downloads one section at a time. Sections that fail keep what was there before.
    private func fetchMissing() async {
        guard let c = client, let a = account else { return }
        loading = true; defer { loading = false }
        var problems: [String] = [], busy: Error?
        for part in Part.allCases where missing.contains(part) {
            do {
                switch part {
                case .liveCategories: let r = try await c.categories("get_live_categories"); guard client === c, account == a else { return }; liveCategories = r
                case .movieCategories: let r = try await c.categories("get_vod_categories"); guard client === c, account == a else { return }; movieCategories = r
                case .seriesCategories: let r = try await c.categories("get_series_categories"); guard client === c, account == a else { return }; seriesCategories = r
                case .channels: let r = try await c.channels(); guard client === c, account == a else { return }; channels = r
                case .movies: let r = try await c.movies(); guard client === c, account == a else { return }; movies = r
                case .series: let r = try await c.series(); guard client === c, account == a else { return }; series = r
                }
                missing.remove(part)
                refreshVisible()
                await saveCache(a, c)     // each section, so closing the app part-way loses nothing
            } catch is CancellationError { return }
            catch XtreamError.busy(let t) { busy = XtreamError.busy(until: t); break }
            catch XtreamError.blocked(let code) { busy = XtreamError.blocked(code); break }
            catch { problems.append(error.localizedDescription) }
        }
        if missing.isEmpty { complete = Date(); retries = 0; guide = [:]; guideFetched = [:] }
        await saveCache(a, c)
        if let busy { error = busy.localizedDescription; retryLater(busy) }
        else if !problems.isEmpty { error = "Part of the library didn't load. " + Array(Set(problems)).joined(separator: " ") }
        else { error = nil }
    }

    private func saveCache(_ a: Account, _ c: XtreamClient) async {
        let pace = await c.pace
        guard account == a else { return }
        LibraryCache(date: complete, info: info, pace: pace, signedIn: signedIn, loaded: Part.allCases.filter { !missing.contains($0) }.map(\.rawValue), liveCategories: liveCategories, movieCategories: movieCategories,
                     seriesCategories: seriesCategories, channels: channels, movies: movies, series: series).save(for: a)
    }

    private func retryLater(_ e: Error) {
        guard case XtreamError.busy(let t) = e, let a = account else { return }
        guard retries < 5 else { error = "Your provider is still limiting requests. Leave it for a while, then press Try Again."; return }
        retries += 1
        retryTask?.cancel()
        retryTask = Task {
            try? await Task.sleep(for: .seconds(max(1, t.timeIntervalSinceNow + 1)))
            guard !Task.isCancelled, account == a else { return }
            retryTask = nil
            await resume(a)
        }
    }

    func signOut() {
        Keychain.clear()
        retryTask?.cancel(); retryTask = nil; retries = 0; missing = Set(Part.allCases); complete = .distantPast; signedIn = nil; wanted = []
        account = nil; client = nil; error = nil; data = UserData(); info = ServerInfo()
        liveCategories = []; movieCategories = []; seriesCategories = []
        channels = []; movies = []; series = []; refreshVisible(); guide = [:]; guideFetched = [:]
    }

    /// Guide requests go out one at a time, newest first, and only for channels still on screen.
    func wantGuide(_ id: Int) {
        if let due = guideFetched[id], due > Date() { return }
        wanted.removeAll { $0 == id }; wanted.append(id)
        guard guideWorker == nil else { return }
        guideWorker = Task {
            while let id = wanted.popLast() {
                await loadGuide(id)
                // Leaves room between guide requests for anything the user clicks.
                try? await Task.sleep(for: .seconds(max(0.6, (await client?.pace ?? 1) * 1.5 - 1)))
            }
            guideWorker = nil
        }
    }
    func dropGuide(_ id: Int) { wanted.removeAll { $0 == id } }

    func loadGuide(_ id: Int) async {
        if let due = guideFetched[id], due > Date() { return }
        guard let c = client else { return }
        do {
            let p = try await c.guide(channel: id)
            guard client === c else { return }
            guide[id] = p
            // Ask again when the known programmes run out; channels without a guide are left alone for hours.
            guideFetched[id] = p.last.map { max(Date().addingTimeInterval(900), $0.start) } ?? Date().addingTimeInterval(6 * 3600)
        } catch XtreamError.busy { wanted = [] }
        catch XtreamError.blocked { wanted = [] }
        catch { guideFetched[id] = Date().addingTimeInterval(600) }
    }

    func nowNext(_ id: Int, at date: Date = Date()) -> (Programme?, Programme?) {
        let list = guide[id] ?? []
        return (list.first { $0.start <= date && $0.end > date }, list.first { $0.start > date })
    }

    // MARK: categories

    /// Categories in the user's order; ones the provider added later go last.
    func categories(_ kind: LibraryKind, includeHidden: Bool = false) -> [Category] {
        let all = kind == .live ? liveCategories : kind == .movie ? movieCategories : seriesCategories
        var rank: [String: Int] = [:]
        for (i, id) in (data.categoryOrder[kind.rawValue] ?? []).enumerated() { rank[id] = i }
        let sorted = all.enumerated().sorted { (rank[$0.element.id] ?? Int.max, $0.offset) < (rank[$1.element.id] ?? Int.max, $1.offset) }.map(\.element)
        return includeHidden ? sorted : sorted.filter { !isHidden(kind, $0.id) }
    }
    func isHidden(_ kind: LibraryKind, _ id: String) -> Bool { data.hiddenCategories.contains("\(kind.rawValue):\(id)") }

    func setCategories(_ kind: LibraryKind, order: [String], hidden: Set<String>) {
        data.categoryOrder[kind.rawValue] = order
        data.hiddenCategories = data.hiddenCategories.filter { !$0.hasPrefix(kind.rawValue + ":") }.union(hidden.map { "\(kind.rawValue):\($0)" })
        refreshVisible(); persist()
    }
    func hideCategory(_ kind: LibraryKind, _ id: String) { data.hiddenCategories.insert("\(kind.rawValue):\(id)"); refreshVisible(); persist() }
    func moveCategoryToTop(_ kind: LibraryKind, _ id: String) {
        data.categoryOrder[kind.rawValue] = [id] + categories(kind, includeHidden: true).map(\.id).filter { $0 != id }
        persist()
    }
    private func refreshVisible() {
        visibleChannels = channels.filter { !isHidden(.live, $0.categoryID) }
        visibleMovies = movies.filter { !isHidden(.movie, $0.categoryID) }
        visibleSeries = series.filter { !isHidden(.series, $0.categoryID) }
    }

    // MARK: favorites and history

    func isFavorite(_ key: String) -> Bool { data.favorites.contains(key) }
    func toggleFavorite(_ key: String) {
        if data.favorites.remove(key) == nil { data.favorites.insert(key) }
        persist()
    }
    func record(_ item: PlayItem) -> WatchRecord? { data.history.first { $0.id == item.id } }
    func resumePoint(_ item: PlayItem) -> Double {
        guard let r = record(item), r.canResume else { return 0 }
        return max(0, r.position - 3)
    }
    func note(_ item: PlayItem, position: Double, duration: Double) {
        guard account != nil else { return }
        data.history.removeAll { $0.id == item.id }
        data.history.insert(WatchRecord(item: item, position: position, duration: duration, date: Date()), at: 0)
        if data.history.count > 200 { data.history.removeLast(data.history.count - 200) }
        persist()
    }
    func forget(_ id: String) { data.history.removeAll { $0.id == id }; persist() }
    private func persist() { if let a = account { data.save(for: a) } }

    var continueWatching: [WatchRecord] {
        var seen = Set<Int>()
        return data.history.filter { r in
            guard r.canResume else { return false }
            if let s = r.item.seriesID { return seen.insert(s).inserted }  // one entry per show
            return true
        }
    }
}
