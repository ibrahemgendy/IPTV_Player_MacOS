import AppKit
import Combine
import SwiftUI

struct Download: Codable, Identifiable {
    enum State: Codable, Equatable { case queued, downloading, paused, done, failed(String) }
    let item: PlayItem
    var state = State.queued
    var bytes: Int64 = 0
    var total: Int64 = 0
    let fileName: String
    var date = Date()
    var id: String { item.id }
    var progress: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : 0 }
}

/// Fetches one file into a ".part" file, continuing from whatever is already there.
final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum End { case complete, dropped(String), limited(Double?), refused(String), cancelled }
    private let url: URL, part: URL, knownTotal: Int64
    private let progress: @Sendable (Int64, Int64) -> Void, finished: @Sendable (End) -> Void
    // Everything below is only touched on the session's serial queue.
    private var session: URLSession!
    private var handle: FileHandle?
    private var bytes: Int64 = 0, total: Int64 = 0, lastReport = Date.distantPast
    private var end: End?

    init(url: URL, part: URL, knownTotal: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void, finished: @escaping @Sendable (End) -> Void) {
        self.url = url; self.part = part; self.knownTotal = knownTotal; self.progress = progress; self.finished = finished
        super.init()
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        session = URLSession(configuration: c, delegate: self, delegateQueue: q)
    }
    func start() {
        bytes = Self.size(part)
        var r = URLRequest(url: url)
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if bytes > 0 { r.setValue("bytes=\(bytes)-", forHTTPHeaderField: "Range") }
        session.dataTask(with: r).resume()
    }
    func cancel() { session.invalidateAndCancel() }
    static func size(_ f: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? NSNumber)?.int64Value ?? 0 }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        end = accept(response)
        completionHandler(end == nil ? .allow : .cancel)
    }
    private func accept(_ response: URLResponse) -> End? {
        guard let h = response as? HTTPURLResponse else { return .refused("The server's reply wasn't understood.") }
        let range = h.value(forHTTPHeaderField: "Content-Range") ?? ""
        let rangeTotal = range.split(separator: "/").last.flatMap { Int64($0) } ?? 0
        switch h.statusCode {
        case 206:
            let from = range.split(whereSeparator: { " -/".contains($0) }).dropFirst().first.flatMap { Int64($0) }
            guard from == bytes, knownTotal == 0 || rangeTotal == 0 || rangeTotal == knownTotal else {
                try? FileManager.default.removeItem(at: part)       // the file on the server changed
                return .dropped("The file changed on the server.")
            }
            total = rangeTotal
        case 200:
            bytes = 0; total = max(0, h.expectedContentLength)      // no resume support: start again
        case 416:
            if rangeTotal > 0, rangeTotal == bytes { total = bytes; return .complete }
            try? FileManager.default.removeItem(at: part)
            return .dropped("The file changed on the server.")
        case 429: return .limited(h.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
        case 404, 410: return .refused("This title isn't available on the server.")
        case 500...599: return .dropped("The server had a problem (\(h.statusCode)).")
        default: return .refused("Your provider refused this download (\(h.statusCode)).")
        }
        if let m = h.mimeType?.lowercased(), m.hasPrefix("text/") || m.contains("mpegurl") || m.contains("json") {
            return .refused("The server didn't send a video file.")
        }
        let free = (try? part.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
        if total > 0, free < total - bytes + 2_000_000_000 { return .refused("Not enough free space on this Mac.") }
        do {
            if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
            let f = try FileHandle(forWritingTo: part)
            if bytes == 0 { try f.truncate(atOffset: 0) } else { try f.seekToEnd() }
            handle = f
        } catch { return .refused("The file couldn't be saved. \(error.localizedDescription)") }
        progress(bytes, total)
        return nil
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard end == nil else { return }
        do { try handle?.write(contentsOf: data) } catch {
            end = .refused("The file couldn't be saved. \(error.localizedDescription)"); dataTask.cancel(); return
        }
        bytes += Int64(data.count)
        if Date().timeIntervalSince(lastReport) > 0.4 { lastReport = Date(); progress(bytes, total) }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close(); handle = nil
        progress(bytes, total)
        if let end { finished(end) }
        else if let e = error as? URLError { finished(e.code == .cancelled ? .cancelled : .dropped(e.localizedDescription)) }
        else if total > 0, bytes < total { finished(.dropped("The connection was cut off.")) }
        else if bytes == 0 { finished(.refused("The server sent an empty file.")) }
        else { finished(.complete) }
        session.finishTasksAndInvalidate()
    }
}

/// Downloads one file at a time and steps aside while something is streaming.
@MainActor final class DownloadManager: ObservableObject {
    @Published private(set) var list: [Download] = []
    @Published private(set) var speed = 0.0                 // bytes a second
    @Published private(set) var note: String?               // why nothing is moving right now
    static var folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("IPTV Player")
    static var delayScale = 1.0                             // shortened by the tests

    var resolveURL: (PlayItem) -> URL? = { _ in nil }
    private var store: URL?
    private var active: (id: String, transfer: Transfer)?
    private var stopped: [CheckedContinuation<Void, Never>] = []
    private var held = false
    private var retryTask: Task<Void, Never>?
    private var tries = 0
    private var sample = (date: Date(), bytes: Int64(0))
    private var lastSave = Date.distantPast
    private var awake: NSObjectProtocol?

    private var bag = Set<AnyCancellable>()

    func connect(account: Published<Account?>.Publisher, player: PlayerController, limit: @escaping () -> Int?, url: @escaping (PlayItem) -> URL?) {
        resolveURL = url
        // The account is published just before it changes, so react on the next turn.
        account.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] in self?.activate($0) }.store(in: &bag)
        player.localFile = { [weak self] in self?.localFile($0) }
        player.willStream = { [weak self] in if (limit() ?? 1) < 2 { await self?.hold() } }
        player.$state.combineLatest(player.$item).debounce(for: .seconds(2), scheduler: RunLoop.main).sink { [weak self, weak player] _ in
            Task { await player?.streamClosed(); if player?.isStreaming != true { self?.release() } }
        }.store(in: &bag)
    }

    // MARK: lists

    func activate(_ a: Account?) {
        haltActive(as: .queued)
        retryTask?.cancel(); retryTask = nil; note = nil; tries = 0
        store = a.map { UserData.file(for: $0).deletingPathExtension().appendingPathExtension("downloads") }
        list = store.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Download].self, from: $0) } ?? []
        for i in list.indices {
            if list[i].state == .downloading { list[i].state = .queued }
            if list[i].state == .done, !FileManager.default.fileExists(atPath: file(list[i]).path) { list[i].state = .failed("The file was moved or deleted.") }
            if list[i].state != .done { list[i].bytes = Transfer.size(part(list[i])) }
        }
        pump()
    }
    func find(_ id: String) -> Download? { list.first { $0.id == id } }
    func file(_ d: Download) -> URL { Self.folder.appendingPathComponent(d.fileName) }
    private func part(_ d: Download) -> URL { Self.folder.appendingPathComponent(d.fileName + ".part") }
    /// The finished file for a title, if it is really there.
    func localFile(_ item: PlayItem) -> URL? {
        guard let d = find(item.id), d.state == .done else { return nil }
        let f = file(d)
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }
    var unfinished: Int { list.filter { $0.state == .queued || $0.state == .downloading }.count }
    var usedSpace: Int64 { list.reduce(0) { $0 + $1.bytes } }

    func add(_ items: [PlayItem]) {
        guard store != nil else { return }
        for item in items where item.kind != .live {
            if let d = find(item.id) { if d.state != .done { resume(item.id) }; continue }
            list.append(Download(item: item, fileName: freeName(item)))
        }
        if held, unfinished > 0 { note = "Waiting while you stream." }
        save(); pump()
    }
    private func freeName(_ item: PlayItem) -> String {
        let bad = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        var base = [item.title, item.subtitle].compactMap { $0 }.joined(separator: " - ").components(separatedBy: bad).joined(separator: " ")
        while base.hasPrefix(".") { base.removeFirst() }
        base = String(base.prefix(120)).trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = "Video" }
        let ext = item.ext.filter { $0.isLetter || $0.isNumber }.isEmpty ? "mp4" : item.ext.filter { $0.isLetter || $0.isNumber }
        var name = "\(base).\(ext)", n = 2
        while list.contains(where: { $0.fileName.lowercased() == name.lowercased() }) || FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(name).path) {
            name = "\(base) \(n).\(ext)"; n += 1
        }
        return name
    }

    // MARK: controls

    func pause(_ id: String) {
        if active?.id == id { haltActive(as: .paused) } else { set(id) { if $0.state != .done { $0.state = .paused } } }
        save(); pump()
    }
    func resume(_ id: String) {
        guard let d = find(id), d.state != .done, d.state != .downloading else { return }
        set(id) { $0.state = .queued }
        tries = 0; retryTask?.cancel(); retryTask = nil; note = nil
        save(); pump()
    }
    /// Finished files go to the Trash, so a mistake can be undone.
    func remove(_ id: String) {
        guard let d = find(id) else { return }
        if active?.id == id { haltActive(as: .paused) }
        if d.state == .done {
            let f = file(d)
            if FileManager.default.fileExists(atPath: f.path) {
                do { try FileManager.default.trashItem(at: f, resultingItemURL: nil) }
                catch { note = "“\(d.fileName)” couldn't be moved to the Trash."; return }
            }
        } else {
            let p = part(d)
            Task { await self.settled(); if self.find(id) == nil { try? FileManager.default.removeItem(at: p) } }
        }
        list.removeAll { $0.id == id }
        save(); pump()
    }

    /// Stops downloading and waits until the connection is closed, because many accounts allow only one.
    func hold() async {
        held = true
        haltActive(as: .queued)
        if unfinished > 0 { note = "Waiting while you stream." }
        await settled()
    }
    func release() {
        guard held else { return }
        held = false; note = nil
        pump()
    }

    private func settled() async {
        guard stopping > 0 else { return }
        await withCheckedContinuation { stopped.append($0) }
    }
    private var stopping = 0

    private func haltActive(as state: Download.State) {
        guard let a = active else { return }
        active = nil; stopping += 1
        set(a.id) { $0.state = state }
        speed = 0; keepAwake(false)
        a.transfer.cancel()
        save()
    }

    // MARK: engine

    private func pump() {
        guard active == nil, stopping == 0, !held, retryTask == nil, let next = list.first(where: { $0.state == .queued }) else { return }
        guard let url = resolveURL(next.item) else {
            // The sign-in isn't ready yet; look again shortly.
            retryTask = Task { try? await Task.sleep(for: .seconds(2)); if !Task.isCancelled { retryTask = nil; pump() } }
            return
        }
        do { try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true) }
        catch { set(next.id) { $0.state = .failed("The Movies folder couldn't be used.") }; save(); return }
        let id = next.id
        var transfer: Transfer!
        transfer = Transfer(url: url, part: part(next), knownTotal: next.total,
            progress: { [weak self] b, t in Task { @MainActor in self?.moved(id, b, t) } },
            finished: { [weak self] end in Task { @MainActor in self?.ended(id, end) } })
        active = (id, transfer)
        set(id) { $0.state = .downloading }
        note = nil; speed = 0; sample = (Date(), next.bytes)
        keepAwake(true); save()
        transfer.start()
    }

    private func moved(_ id: String, _ bytes: Int64, _ total: Int64) {
        guard active?.id == id else { set(id) { if $0.state != .done { $0.bytes = max($0.bytes, bytes) } }; return }
        set(id) { $0.bytes = bytes; if total > 0 { $0.total = total } }
        let dt = Date().timeIntervalSince(sample.date)
        if dt >= 1 {
            let now = Double(bytes - sample.bytes) / dt
            if now > 0 { tries = 0 }
            speed = speed == 0 ? max(0, now) : speed * 0.6 + max(0, now) * 0.4
            sample = (Date(), bytes)
        }
        if Date().timeIntervalSince(lastSave) > 10 { save() }
    }

    private func ended(_ id: String, _ end: Transfer.End) {
        if active?.id != id {       // stopped on purpose
            Task {
                try? await Task.sleep(for: .seconds(1))     // the server needs a moment to notice the closed connection
                stopping = max(0, stopping - 1)
                if stopping == 0 { stopped.forEach { $0.resume() }; stopped = []; pump() }
            }
            return
        }
        active = nil; speed = 0; keepAwake(false)
        switch end {
        case .complete:
            tries = 0
            if let d = find(id) {
                do {
                    try FileManager.default.moveItem(at: part(d), to: file(d))
                    set(id) { $0.state = .done; $0.bytes = Transfer.size(self.file(d)); $0.total = $0.bytes; $0.date = Date() }
                } catch { set(id) { $0.state = .failed("The finished file couldn't be saved.") } }
            }
        case .refused(let why): set(id) { $0.state = .failed(why) }
        case .cancelled: set(id) { $0.state = .queued }
        case .dropped(let why): again(id, why: "Reconnecting…", give: why, after: [3, 10, 30, 60, 120, 300])
        case .limited(let after):
            let steps = [120.0, 300, 900, 1800]
            again(id, why: "Your provider is limiting requests. Waiting before trying again.", give: "Your provider keeps limiting requests. Try again later.",
                  after: after.map { a in steps.map { max(min(a, 3600), $0 / 4) } } ?? steps)
        }
        save(); pump()
    }
    private func again(_ id: String, why: String, give: String, after steps: [Double]) {
        guard tries < steps.count else { tries = 0; set(id) { $0.state = .failed(give) }; return }
        let wait = steps[tries] * Self.delayScale
        tries += 1
        set(id) { $0.state = .queued }
        note = why
        retryTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            retryTask = nil
            pump()
        }
    }

    private func set(_ id: String, _ change: (inout Download) -> Void) {
        if let i = list.firstIndex(where: { $0.id == id }) { change(&list[i]) }
    }
    private func save() {
        lastSave = Date()
        guard let store else { return }
        try? FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(list).write(to: store, options: .atomic)
    }
    func saveNow() { save() }
    private func keepAwake(_ on: Bool) {
        if on, awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Downloading") }
        else if !on, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
    }
}

// MARK: - Views

func sizeText(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

/// Shows the state of one title and does the obvious next thing when clicked.
struct DownloadButton: View {
    @EnvironmentObject var downloads: DownloadManager
    let item: PlayItem
    var labelled = false
    var body: some View {
        let d = downloads.find(item.id)
        let (symbol, text): (String, String) = switch d?.state {
        case nil: ("arrow.down.circle", "Download")
        case .queued: ("clock", "Waiting")
        case .downloading: ("pause.circle", "Pause (\(Int((d?.progress ?? 0) * 100))%)")
        case .paused: ("arrow.clockwise.circle", "Resume Download")
        case .failed: ("exclamationmark.circle", "Try Download Again")
        case .done: ("checkmark.circle.fill", "Downloaded")
        }
        Button {
            switch d?.state {
            case nil: downloads.add([item])
            case .queued, .downloading: downloads.pause(item.id)
            case .paused, .failed: downloads.resume(item.id)
            case .done: break
            }
        } label: { if labelled { Label(text, systemImage: symbol) } else { Image(systemName: symbol).font(.title3) } }
        .disabled(d?.state == .done).help(text).accessibilityLabel(text)
    }
}

struct DownloadsView: View {
    @EnvironmentObject var downloads: DownloadManager
    @EnvironmentObject var player: PlayerController
    @State private var removing: Download?

    var body: some View {
        if downloads.list.isEmpty {
            ContentUnavailableView("No downloads yet", systemImage: "arrow.down.circle",
                                   description: Text("Open a movie or an episode and click Download. It will play without internet."))
        } else {
            VStack(spacing: 0) {
                List(downloads.list) { d in row(d) }
                Divider()
                HStack {
                    Text(downloads.note ?? "\(sizeText(downloads.usedSpace)) used").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.open(DownloadManager.folder) }
                }.padding(12)
            }
            .confirmationDialog(removing?.state == .done ? "Move “\(removing?.item.title ?? "")” to the Trash?" : "Cancel this download?",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { d in
                Button(d.state == .done ? "Move to Trash" : "Cancel Download", role: .destructive) { downloads.remove(d.id) }
                Button("Keep", role: .cancel) {}
            } message: { d in Text(d.state == .done ? "You can put it back from the Trash." : "The part already downloaded is deleted.") }
        }
    }

    private func row(_ d: Download) -> some View {
        HStack(spacing: 14) {
            RemoteImage(address: d.item.image, symbol: "film").frame(width: 46, height: 69).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(d.item.title).fontWeight(.medium).lineLimit(1)
                if let s = d.item.subtitle { Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if d.state != .done { ProgressView(value: d.progress).controlSize(.small) }
                Text(detail(d)).font(.caption).foregroundStyle(isFailed(d) ? .red : .secondary).monospacedDigit().lineLimit(2)
            }
            Spacer()
            if d.state == .done {
                Button { play(d) } label: { Label("Play", systemImage: "play.fill") }.buttonStyle(.borderedProminent)
            } else { DownloadButton(item: d.item).buttonStyle(.borderless) }
            Button { removing = d } label: { Image(systemName: d.state == .done ? "trash" : "xmark.circle").font(.title3) }
                .buttonStyle(.borderless).help(d.state == .done ? "Move to Trash" : "Cancel Download")
                .accessibilityLabel(d.state == .done ? "Move to Trash" : "Cancel Download")
        }
        .padding(.vertical, 6)
        .contextMenu {
            if d.state == .done {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([downloads.file(d)]) }
                Button("Play from the Beginning") { play(d, from: 0) }
            }
        }
    }
    private func isFailed(_ d: Download) -> Bool { if case .failed = d.state { return true }; return false }
    private func detail(_ d: Download) -> String {
        let amount = d.total > 0 ? "\(sizeText(d.bytes)) of \(sizeText(d.total))" : sizeText(d.bytes)
        switch d.state {
        case .queued: return d.bytes > 0 ? "Waiting · \(amount)" : "Waiting"
        case .paused: return "Paused · \(amount)"
        case .failed(let why): return why
        case .done: return sizeText(d.bytes)
        case .downloading:
            guard downloads.speed > 1000 else { return amount }
            var text = "\(amount) · \(sizeText(Int64(downloads.speed)))/s"
            if d.total > 0 {
                let left = Double(d.total - d.bytes) / downloads.speed
                text += left < 60 ? " · less than a minute left" : " · about \(Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes], width: .wide))) left"
            }
            return text
        }
    }
    private func play(_ d: Download, from: Double? = nil) {
        let queue = d.item.seriesID == nil ? [] : downloads.list.filter { $0.state == .done && $0.item.seriesID == d.item.seriesID }
            .map(\.item).sorted { ($0.subtitle ?? "").localizedStandardCompare($1.subtitle ?? "") == .orderedAscending }
        player.play(d.item, queue: queue, from: from)
    }
}
