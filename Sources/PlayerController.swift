import AppKit
import Combine
import MediaPlayer

@MainActor final class PlayerController: ObservableObject {
    enum State: Equatable { case idle, opening, playing, paused, buffering, reconnecting, finished, failed(String) }

    @Published private(set) var item: PlayItem?
    @Published private(set) var queue: [PlayItem] = []
    @Published private(set) var state = State.idle
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var audioTracks: [Track] = []
    @Published private(set) var subtitleTracks: [Track] = []
    @Published private(set) var audioTrack = -1
    @Published private(set) var subtitleTrack = -1
    @Published private(set) var engine: (any Engine)?
    @Published var volume = UserDefaults.standard.object(forKey: "volume") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(volume, forKey: "volume"); applyVolume() }
    }
    @Published var muted = false { didSet { applyVolume() } }
    @Published var rate = 1.0 { didSet { engine?.setRate(rate) } }
    @Published private(set) var sound = SoundSettings()
    @Published var shareMode = false
    @Published var autoplayNext = UserDefaults.standard.object(forKey: "autoplayNext") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoplayNext, forKey: "autoplayNext") }
    }

    @Published private(set) var subtitleFile: String?          // name of a loaded file
    @Published private(set) var subtitleDelay = 0.0
    @Published private(set) var subtitleSize = UserDefaults.standard.object(forKey: "subtitleSize") as? Int ?? 100
    @Published private(set) var countdown: Int?
    @Published private(set) var notice: String?
    @Published private(set) var isReplaying = false

    private var subtitleURL: URL?
    private var subtitlePending = false
    /// A track the user picked, described so it can be found again after a reconnect or in the other engine.
    private struct Choice {
        let index: Int, count: Int, name: String, isOff: Bool
        init?(_ id: Int, in list: [Track]) {
            guard let i = list.firstIndex(where: { $0.id == id }) else { return nil }
            index = i; count = list.count; name = list[i].name; isOff = id == -1
        }
        /// `settled` allows a best guess once the stream has had time to list all its tracks.
        func find(in list: [Track], settled: Bool) -> Track? {
            if isOff { return list.first { $0.id == -1 } }
            if list.count == count { return list[index] }
            guard settled else { return nil }
            let word = name.split(separator: " ").first.map(String.init) ?? name
            return list.first { $0.name.localizedCaseInsensitiveContains(word) } ?? (list.indices.contains(index) ? list[index] : nil)
        }
    }
    private var chosenAudio: Choice?, chosenSubtitle: Choice?
    private var restoreAudio: Choice?, restoreSubtitle: Choice?
    private var replayEnd = 0.0, replayStart = 0.0, replayPrevious = -1
    private var countdownTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    /// Settings FaceTime mode turns on; remembered between launches.
    private var faceTimePreset: SoundSettings = {
        UserDefaults.standard.data(forKey: "faceTimeSound").flatMap { try? JSONDecoder().decode(SoundSettings.self, from: $0) }
            ?? SoundSettings(boost: 6, evenVolume: true, clearDialogue: true)
    }()

    var resolveURL: ((PlayItem, String) -> URL?)?
    /// A downloaded copy, which is used instead of the stream.
    var localFile: (PlayItem) -> URL? = { _ in nil }
    /// Called before a stream opens, so downloads can free up the connection.
    var willStream: (() async -> Void)?
    var liveFormats: () -> [String] = { ["m3u8", "ts"] }
    var onProgress: ((PlayItem, Double, Double) -> Void)?
    var resumePoint: (PlayItem) -> Double = { _ in 0 }
    var engineOptions: [String] = []    // used by the tests to capture sound to a file

    private var generation = 0
    private var teardown: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var timer: Timer?
    private var userPaused = false
    private var forceVLC = false
    private var everPlayed = false
    private var attempts = 0
    private var lastMove = Date()
    private var openedAt = Date()
    private var healthySince: Date?
    private var lastSaved = Date.distantPast
    private var tickCount = 0
    private var awake: NSObjectProtocol?
    private var pendingSeek: Double?

    /// True while a stream from the server is, or is about to be, open.
    var isStreaming: Bool {
        guard let item, localFile(item) == nil else { return false }
        switch state { case .idle, .finished, .failed: return false; default: return true }
    }

    var isLive: Bool { item?.kind == .live }
    var isActive: Bool { item != nil }
    var isPaused: Bool { userPaused }
    var faceTimeMode: Bool { shareMode && sound.isActive }
    var usesApplePlayer: Bool { engine is AppleEngine }

    init() { setUpMediaKeys() }

    // MARK: opening

    func play(_ item: PlayItem, queue: [PlayItem] = [], from start: Double? = nil) {
        saveProgress()
        let begin = start ?? resumePoint(item)
        self.item = item
        self.queue = queue
        forceVLC = false; everPlayed = false; attempts = 0; userPaused = false
        duration = 0
        cancelCountdown(); isReplaying = false; notice = nil
        subtitleURL = nil; subtitleFile = nil; subtitleDelay = 0; chosenAudio = nil; chosenSubtitle = nil
        open(at: begin)
        onProgress?(item, begin, 0)
        updateNowPlaying()
    }

    func streamClosed() async { await teardown?.value }

    private func dropEngine() {
        generation += 1
        retryTask?.cancel(); retryTask = nil
        guard let old = engine else { return }
        engine = nil
        // Many accounts allow a single connection: the old stream must be closed before a new one opens.
        teardown = Task { [previous = teardown] in await previous?.value; await old.shutdown() }
    }

    private func open(at start: Double, as newState: State = .opening) {
        guard let item else { return }
        dropEngine()
        let g = generation
        state = newState; position = start; pendingSeek = nil
        audioTracks = []; subtitleTracks = []; audioTrack = -1; subtitleTrack = -1
        restoreAudio = chosenAudio; restoreSubtitle = chosenSubtitle; subtitlePending = subtitleURL != nil
        lastMove = Date(); openedAt = Date(); healthySince = nil
        startTimer()
        Task {
            await teardown?.value
            guard g == generation else { return }
            let local = localFile(item)
            if local == nil { await willStream?(); guard g == generation else { return } }
            let formats = liveFormats()
            let appleFormat = item.kind == .live ? (formats.contains("m3u8") ? "m3u8" : "ts") : item.ext.lowercased()
            let useApple = !forceVLC && !sound.isActive && subtitleURL == nil && subtitleDelay == 0 && ["m3u8", "mp4", "m4v", "mov"].contains(appleFormat)
            let liveFormat = useApple ? "m3u8" : (formats.contains("ts") ? "ts" : formats.first ?? "ts")
            guard let url = local ?? resolveURL?(item, liveFormat) else { state = .failed("This title has no playable address."); return }
            let e: any Engine = useApple ? AppleEngine() : VLCEngine(sound: sound, subtitleSize: subtitleSize, extraOptions: engineOptions)
            e.onEvent = { [weak self] ev in
                guard let self, g == self.generation else { return }
                self.handle(ev)
            }
            engine = e
            applyVolume()
            e.setSubtitleSize(subtitleSize)
            e.load(url, at: start)
            if rate != 1 { e.setRate(rate) }
            if userPaused { e.pause() }
            openedAt = Date(); lastMove = Date()
        }
    }

    func stop() {
        saveProgress()
        cancelCountdown(); isReplaying = false
        dropEngine()
        timer?.invalidate(); timer = nil
        item = nil; queue = []; state = .idle; position = 0; duration = 0
        keepAwake(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    func retry() { attempts = 0; forceVLC = false; userPaused = false; open(at: isLive ? 0 : position) }

    // MARK: failures

    private func handle(_ event: EngineEvent) {
        switch event {
        case .ended:
            if isLive { reconnect() }
            else if duration > 0, position < duration - max(15, duration * 0.02) { reconnect() }  // cut off early
            else if !everPlayed { reconnect() }
            else { finish() }
        case .failed:
            if usesApplePlayer, !everPlayed { forceVLC = true; open(at: position) }  // format Apple can't open
            else { reconnect() }
        }
    }

    private func finish() {
        if let item { onProgress?(item, duration, duration) }
        everPlayed = false
        if item?.kind == .episode, autoplayNext, let n = neighbour(1) { play(n, queue: queue, from: 0) }
        else { dropEngine(); state = .finished; position = duration; timer?.invalidate(); timer = nil; keepAwake(false) }
    }

    private func reconnect() {
        guard retryTask == nil else { return }
        let limit = everPlayed ? 8 : 2
        guard attempts < limit else {
            dropEngine(); keepAwake(false)
            state = .failed(everPlayed ? "The connection dropped and couldn't be restored."
                                       : "This stream won't open. It may be offline, or another device may be using your account.")
            return
        }
        let wait = [1.0, 2, 4, 8, 12][min(attempts, 4)]
        attempts += 1
        let at = isLive ? 0 : position
        dropEngine()
        state = .reconnecting
        retryTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            retryTask = nil
            open(at: at, as: .reconnecting)
        }
    }

    // MARK: clock

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard let engine, item != nil else { return }
        tickCount += 1
        let now = Date(), t = engine.time
        if engine.duration > 0, !isLive, abs(engine.duration - duration) > 0.5 { duration = engine.duration }

        if userPaused {
            lastMove = now
            if abs(t - position) > 0.05, t > 0, pendingSeek == nil { engine.pause(); position = t; everPlayed = true }  // paused while still opening
            if state != .paused, everPlayed { state = .paused }
        } else if abs(t - position) > 0.05, t > 0 {
            if let target = pendingSeek, abs(t - target) > 3, now.timeIntervalSince(lastMove) < 2 { return }
            pendingSeek = nil
            position = t; lastMove = now
            if state != .playing { state = .playing; everPlayed = true; updateNowPlaying() }
            if healthySince == nil { healthySince = now }
            if let h = healthySince, now.timeIntervalSince(h) > 30 { attempts = 0 }
        } else {
            let quiet = now.timeIntervalSince(lastMove)
            if quiet > 1.5, state == .playing { state = .buffering; healthySince = nil }
            if quiet > 20 { if usesApplePlayer, !everPlayed { forceVLC = true; open(at: position) } else { reconnect() }; return }
        }

        // Sound but no picture means Apple's player lacks the video codec.
        if usesApplePlayer, state == .playing, !engine.hasVideo, let h = healthySince, now.timeIntervalSince(h) > 4 {
            forceVLC = true; open(at: isLive ? 0 : position); return
        }
        if tickCount % 4 == 0 {
            applyVolume()
            if audioTracks != engine.audioTracks { audioTracks = engine.audioTracks }
            if subtitleTracks != engine.subtitleTracks { subtitleTracks = engine.subtitleTracks }
            if audioTrack != engine.audioTrack { audioTrack = engine.audioTrack }
            if subtitleTrack != engine.subtitleTrack { subtitleTrack = engine.subtitleTrack }
        }
        restoreChoices()
        if isReplaying, position > replayEnd || position < replayStart - 4 { endReplay() }
        if state == .playing, now.timeIntervalSince(lastSaved) > 10 { saveProgress() }
        keepAwake(!userPaused)
    }

    private func saveProgress() {
        guard let item, everPlayed, item.kind != .live, duration > 0, state != .finished else { return }
        lastSaved = Date()
        onProgress?(item, position, duration)
    }

    private func keepAwake(_ on: Bool) {
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Playing video")
        } else if !on, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
    }

    // MARK: controls

    func togglePause() {
        if case .failed = state { retry(); return }
        if state == .finished { if let item { play(item, queue: queue, from: 0) }; return }
        guard item != nil else { return }
        cancelCountdown()
        userPaused.toggle()
        if userPaused { engine?.pause(); state = .paused; saveProgress() }
        else if isLive, everPlayed { open(at: 0) }       // rejoin live TV at the current moment
        else { engine?.play(); state = everPlayed ? .playing : .opening; lastMove = Date() }
        updateNowPlaying()
    }

    func seek(to t: Double) {
        guard !isLive, duration > 0, let engine else { return }
        let target = max(0, min(t, duration - 1))
        engine.seek(target); position = target; pendingSeek = target; lastMove = Date()
        updateNowPlaying()
    }
    func skip(_ s: Double) { seek(to: position + s) }
    func changeVolume(_ d: Double) { muted = false; volume = max(0, min(1, volume + d)) }
    func selectAudio(_ id: Int) {
        engine?.audioTrack = id; audioTrack = id
        chosenAudio = Choice(id, in: audioTracks); restoreAudio = nil
    }
    func selectSubtitle(_ id: Int) {
        isReplaying = false
        showSubtitle(id)
        chosenSubtitle = Choice(id, in: subtitleTracks); restoreSubtitle = nil
    }
    private func showSubtitle(_ id: Int) { engine?.subtitleTrack = id; subtitleTrack = id }

    // MARK: subtitles

    static let subtitleTypes = ["srt", "vtt", "ass", "ssa", "sub"]

    func loadSubtitles(_ file: URL) {
        guard item != nil else { return }
        guard let ready = Self.readableSubtitles(file) else { say("That subtitle file couldn't be read."); return }
        subtitleURL = ready; subtitleFile = file.lastPathComponent; chosenSubtitle = nil; restoreSubtitle = nil; isReplaying = false
        if engine is VLCEngine, everPlayed { subtitlePending = true } else { reopen() }
    }

    /// Subtitle files come in many old text encodings, so a UTF-8 copy is made for the player.
    static func readableSubtitles(_ file: URL) -> URL? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size < 20_000_000,
              let data = try? Data(contentsOf: file) else { return nil }
        var text = String(data: data, encoding: .utf8)
        if text == nil {
            var found: NSString?
            let e = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &found, usedLossyConversion: nil)
            if e != 0 { text = found as String? }
        }
        guard let text, !text.contains("\0") else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("IPTV Player Subtitles")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(file.pathExtension.lowercased())
        do { try text.write(to: copy, atomically: true, encoding: .utf8); return copy } catch { return nil }
    }

    func setSubtitleSize(_ percent: Int) {
        guard percent != subtitleSize else { return }
        subtitleSize = percent
        UserDefaults.standard.set(percent, forKey: "subtitleSize")
        if engine is VLCEngine { reopen() } else { engine?.setSubtitleSize(percent) }
    }

    func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = max(-60, min(60, (seconds * 4).rounded() / 4))
        if let vlc = engine as? VLCEngine { vlc.setSubtitleDelay(subtitleDelay) } else if subtitleDelay != 0 { reopen() }
    }

    private func reopen() { if item != nil, state != .finished { open(at: isLive ? 0 : position) } }

    /// Puts back the file, timing and tracks the user picked once a reopened stream is ready for them.
    private func restoreChoices() {
        guard let engine, everPlayed, engine.time > 0 else { return }
        if let vlc = engine as? VLCEngine {
            if subtitlePending, let url = subtitleURL { subtitlePending = false; vlc.addSubtitles(url); return }
            if tickCount % 4 == 0 { vlc.setSubtitleDelay(subtitleDelay) }
        }
        let settled = Date().timeIntervalSince(openedAt) > 5
        if let c = restoreAudio, let t = c.find(in: engine.audioTracks, settled: settled) { restoreAudio = nil; engine.audioTrack = t.id }
        if let c = restoreSubtitle, let t = c.find(in: engine.subtitleTracks, settled: settled) { restoreSubtitle = nil; engine.subtitleTrack = t.id }
    }

    // MARK: movie night

    /// Pauses, counts 3, 2, 1 over the picture, then plays.
    func startCountdown() {
        guard item != nil, !isLive, countdown == nil, engine != nil else { return }
        if !userPaused { togglePause() }
        countdown = 3
        countdownTask = Task {
            for n in [2, 1, 0] {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if n > 0 { countdown = n }
            }
            countdown = nil; countdownTask = nil
            if userPaused { togglePause() }
        }
    }
    func cancelCountdown() { countdownTask?.cancel(); countdownTask = nil; countdown = nil }

    /// Goes back 10 seconds and shows subtitles until the missed part has played again.
    func whatDidTheySay() {
        guard !isLive, duration > 0, engine != nil else { return }
        let end = isReplaying ? replayEnd : position + 1
        if !isReplaying, subtitleTrack == -1 {
            if let track = preferredSubtitle {
                replayPrevious = subtitleTrack; replayEnd = end; isReplaying = true
                showSubtitle(track)     // before the jump, so the first line isn't missed
            } else { say("This title has no subtitles. You can load a file from the subtitles button.") }
        }
        replayStart = max(0, position - 10)
        skip(-10)
        if userPaused { togglePause() }
    }
    private func endReplay() { isReplaying = false; showSubtitle(replayPrevious) }

    private var preferredSubtitle: Int? {
        let list = subtitleTracks.filter { $0.id != -1 }
        if subtitleURL != nil { return list.last?.id }
        let full = list.filter { !$0.name.localizedCaseInsensitiveContains("forced") }
        let english = Locale(identifier: "en")
        for code in Locale.preferredLanguages.compactMap({ Locale(identifier: $0).language.languageCode?.identifier }) {
            if let name = english.localizedString(forLanguageCode: code), let t = full.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) { return t.id }
        }
        return (full.first ?? list.first)?.id
    }

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { notice = nil } }
    }
    private func applyVolume() { engine?.setVolume(volume, muted: muted) }

    func neighbour(_ step: Int) -> PlayItem? {
        guard let item, let i = queue.firstIndex(where: { $0.id == item.id }), queue.indices.contains(i + step) else { return nil }
        return queue[i + step]
    }
    func setQueue(_ q: [PlayItem], ifPlaying id: String) { if item?.id == id { queue = q } }
    func jump(_ step: Int) { if let n = neighbour(step) { play(n, queue: queue) } }

    // MARK: call sound

    func setSound(_ new: SoundSettings) {
        let old = sound
        guard new != old else { return }
        sound = new
        if new.isActive, shareMode {
            faceTimePreset = new
            if let d = try? JSONEncoder().encode(new) { UserDefaults.standard.set(d, forKey: "faceTimeSound") }
        }
        guard engine != nil else { return }
        if old.isActive, new.isActive, let vlc = engine as? VLCEngine { vlc.updateSound(new) }
        else { open(at: isLive ? 0 : position) }   // switching processing on or off needs a fresh stream
    }

    func setFaceTimeMode(_ on: Bool) {
        shareMode = on
        setSound(on ? faceTimePreset : SoundSettings())
    }

    // MARK: media keys

    private func setUpMediaKeys() {
        let c = MPRemoteCommandCenter.shared()
        func on(_ cmd: MPRemoteCommand, _ f: @escaping @MainActor (PlayerController) -> Void) {
            cmd.addTarget { [weak self] _ in
                DispatchQueue.main.async { if let self, self.isActive { f(self) } }
                return .success
            }
        }
        on(c.togglePlayPauseCommand) { $0.togglePause() }
        on(c.playCommand) { if $0.userPaused { $0.togglePause() } }
        on(c.pauseCommand) { if !$0.userPaused { $0.togglePause() } }
        on(c.nextTrackCommand) { $0.jump(1) }
        on(c.previousTrackCommand) { $0.jump(-1) }
    }

    private func updateNowPlaying() {
        guard let item else { return }
        var i: [String: Any] = [MPMediaItemPropertyTitle: item.title, MPNowPlayingInfoPropertyIsLiveStream: isLive,
                                MPNowPlayingInfoPropertyPlaybackRate: userPaused ? 0 : rate]
        if let s = item.subtitle { i[MPMediaItemPropertyArtist] = s }
        if !isLive, duration > 0 {
            i[MPMediaItemPropertyPlaybackDuration] = duration
            i[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = i
        MPNowPlayingInfoCenter.default().playbackState = userPaused ? .paused : .playing
    }
}
