import AVKit
import VLCKit

struct Track: Identifiable, Hashable { let id: Int; let name: String }

struct SoundSettings: Codable, Equatable {
    var boost: Double = 0        // dB added before the limiter
    var evenVolume = false
    var clearDialogue = false
    var isActive: Bool { boost > 0 || evenVolume || clearDialogue }
}

enum EngineEvent { case ended, failed }

@MainActor protocol Engine: AnyObject {
    var view: NSView { get }
    var onEvent: ((EngineEvent) -> Void)? { get set }
    var time: Double { get }
    var duration: Double { get }
    var hasVideo: Bool { get }
    var audioTracks: [Track] { get }
    var subtitleTracks: [Track] { get }
    var audioTrack: Int { get set }
    var subtitleTrack: Int { get set }
    func load(_ url: URL, at start: Double)
    func play()
    func pause()
    func seek(_ t: Double)
    func setVolume(_ v: Double, muted: Bool)
    func setRate(_ r: Double)
    func setSubtitleSize(_ percent: Int)
    /// Cheap to call often: it only acts when something changed.
    func setPicture(_ mode: PictureMode, screen: CGSize)
    func shutdown() async
}

/// How the picture is sized in full screen. In a window the whole picture is always shown.
enum PictureMode: String, CaseIterable, Identifiable {
    case fit, fill, zoom, stretch
    var id: String { rawValue }
    var name: String {
        switch self {
        case .fit: return "Whole Picture"
        case .fill: return "Fill Screen"
        case .zoom: return "Zoom In More"
        case .stretch: return "Stretch"
        }
    }
    /// The centred part of the picture to show, as fractions of its width and height.
    /// Zoom also cuts away black bars that are part of the video itself, as in most wide movies saved as 16:9.
    func visible(video: Double, screen: Double) -> CGSize {
        guard self == .fill || self == .zoom, video > 0, screen > 0 else { return CGSize(width: 1, height: 1) }
        let content = self == .zoom ? max(video, 2.39) : video
        return content > screen ? CGSize(width: screen / content, height: video / content) : CGSize(width: 1, height: video / screen)
    }
}

// MARK: - Apple's player

final class LayerView: NSView {
    let playerLayer = AVPlayerLayer()
    var mode = PictureMode.fit { didSet { if mode != oldValue { needsLayout = true } } }
    var video = CGSize.zero { didSet { if video != oldValue { needsLayout = true } } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.masksToBounds = true
        layer?.addSublayer(playerLayer)
        caption.alignment = .center; caption.textColor = .white; caption.maximumNumberOfLines = 4; caption.isHidden = true
        caption.wantsLayer = true
        let s = NSShadow(); s.shadowColor = .black; s.shadowBlurRadius = 5; caption.shadow = s
        addSubview(caption)
    }
    private let caption = NSTextField(wrappingLabelWithString: "")
    private var captionSize = 100
    func show(caption text: String, size: Int) {
        guard caption.stringValue != text || captionSize != size else { return }
        caption.stringValue = text; captionSize = size; caption.isHidden = text.isEmpty; needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.videoGravity = mode == .fit ? .resizeAspect : mode == .fill ? .resizeAspectFill : .resize
        playerLayer.frame = bounds
        if mode == .zoom, video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 {
            let part = mode.visible(video: video.width / video.height, screen: bounds.width / bounds.height)
            let w = bounds.width / part.width, h = bounds.height / part.height
            playerLayer.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        }
        CATransaction.commit()
        caption.font = .systemFont(ofSize: max(12, bounds.height * 0.045 * Double(captionSize) / 100), weight: .semibold)
        let width = bounds.width * 0.86, height = caption.sizeThatFits(NSSize(width: width, height: bounds.height)).height
        caption.frame = NSRect(x: (bounds.width - width) / 2, y: bounds.height * 0.06, width: width, height: height)
    }
}

private final class CaptionReceiver: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    var text = "", changed: (() -> Void)?
    func legibleOutput(_ o: AVPlayerItemLegibleOutput, didOutputAttributedStrings s: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime t: CMTime) {
        text = s.map(\.string).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines); changed?()
    }
    func outputSequenceWasFlushed(_ o: AVPlayerItemOutput) { text = ""; changed?() }
}

@MainActor final class AppleEngine: Engine {
    let player = AVPlayer()
    private let surface = LayerView()
    let pip: AVPictureInPictureController?
    var view: NSView { surface }
    var onEvent: ((EngineEvent) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var statusWatch: NSKeyValueObservation?
    private var audio: AVMediaSelectionGroup?
    private var subs: AVMediaSelectionGroup?
    private var rate: Float = 1
    private var subtitleSize = 100
    private let captions = AVPlayerItemLegibleOutput()
    private let captionText = CaptionReceiver()

    init() {
        surface.playerLayer.player = player
        pip = AVPictureInPictureController.isPictureInPictureSupported() ? AVPictureInPictureController(playerLayer: surface.playerLayer) : nil
    }

    func load(_ url: URL, at start: Double) {
        let item = AVPlayerItem(url: url)
        statusWatch = item.observe(\.status) { [weak self] item, _ in
            let status = item.status
            Task { @MainActor in
                guard let self else { return }
                if status == .failed { self.onEvent?(.failed) }
                if status == .readyToPlay { await self.loadTracks() }
            }
        }
        for (name, event) in [(AVPlayerItem.didPlayToEndTimeNotification, EngineEvent.ended),
                              (AVPlayerItem.failedToPlayToEndTimeNotification, .failed)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onEvent?(event) }
            })
        }
        captionText.changed = { [weak self] in guard let self else { return }; self.surface.show(caption: self.captions.suppressesPlayerRendering ? self.captionText.text : "", size: self.subtitleSize) }
        captions.setDelegate(captionText, queue: .main)
        captions.suppressesPlayerRendering = false
        item.add(captions)
        player.replaceCurrentItem(with: item)
        setSubtitleSize(subtitleSize)
        if start > 0 { seek(start) }
        play()
    }

    private func loadTracks() async {
        guard let asset = player.currentItem?.asset else { return }
        audio = try? await asset.loadMediaSelectionGroup(for: .audible)
        subs = try? await asset.loadMediaSelectionGroup(for: .legible)
    }

    var time: Double { let t = player.currentTime().seconds; return t.isFinite ? t : 0 }
    var duration: Double { let d = player.currentItem?.duration.seconds ?? 0; return d.isFinite ? d : 0 }
    var hasVideo: Bool { (player.currentItem?.presentationSize ?? .zero) != .zero }
    var audioTracks: [Track] { list(audio) }
    var subtitleTracks: [Track] {
        let l = list(subs); return l.isEmpty ? [] : [Track(id: -1, name: "Off")] + l
    }
    private func list(_ g: AVMediaSelectionGroup?) -> [Track] {
        // Apple adds a "Forced" twin for each subtitle track; it only covers foreign-language lines and VLC has no equivalent.
        (g?.options ?? []).enumerated().filter { !$0.element.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
            .map { Track(id: $0.offset, name: $0.element.displayName) }
    }
    private func selected(_ g: AVMediaSelectionGroup?) -> Int {
        guard let g, let o = player.currentItem?.currentMediaSelection.selectedMediaOption(in: g) else { return -1 }
        return g.options.firstIndex(of: o) ?? -1
    }
    private func select(_ i: Int, _ g: AVMediaSelectionGroup?) {
        guard let g else { return }
        player.currentItem?.select(g.options.indices.contains(i) ? g.options[i] : nil, in: g)
    }
    var audioTrack: Int { get { selected(audio) } set { select(newValue, audio) } }
    var subtitleTrack: Int { get { selected(subs) } set { select(newValue, subs) } }

    func play() { player.defaultRate = rate; player.play() }
    func pause() { player.pause() }
    func seek(_ t: Double) {
        let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
    }
    func setVolume(_ v: Double, muted: Bool) { player.volume = Float(v); player.isMuted = muted }
    func setSubtitleSize(_ percent: Int) {
        subtitleSize = percent
        var style: [String: Any] = [:]
        if percent != 100 { style[kCMTextMarkupAttribute_RelativeFontSize as String] = percent }
        // An empty list, never nil: going back to nil while playing crashes AVFoundation (macOS 27.3).
        player.currentItem?.textStyleRules = style.isEmpty ? [] : AVTextStyleRule(textMarkupAttributes: style).map { [$0] } ?? []
    }
    func setPicture(_ mode: PictureMode, screen: CGSize) {
        surface.video = player.currentItem?.presentationSize ?? .zero
        surface.mode = mode
        // Zooming cuts off the bottom of the picture, where Apple draws subtitles, so they are drawn here instead.
        let own = mode == .zoom
        if captions.suppressesPlayerRendering != own { captions.suppressesPlayerRendering = own }
        surface.show(caption: own && subtitleTrack != -1 ? captionText.text : "", size: subtitleSize)
    }
    func setRate(_ r: Double) { rate = Float(r); if player.rate != 0 { player.rate = rate } ; player.defaultRate = rate }

    func shutdown() async {
        onEvent = nil; statusWatch = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
        player.pause(); player.replaceCurrentItem(with: nil)
        surface.removeFromSuperview()
    }
}

// MARK: - VLC

private final class VLCEvents: NSObject, VLCMediaPlayerDelegate {
    var handler: ((EngineEvent) -> Void)?
    func mediaPlayerStateChanged(_ n: Notification) {
        guard let p = n.object as? VLCMediaPlayer else { return }
        let event: EngineEvent
        switch p.state {
        case .ended: event = .ended
        case .error: event = .failed
        default: return
        }
        DispatchQueue.main.async { self.handler?(event) }
    }
}

@MainActor final class VLCEngine: Engine {
    /// Speech lives roughly between 1 and 6 kHz; the bands are 60 Hz ... 16 kHz.
    static let dialogueCurve: [Float] = [-5, -4, -2, 0, 3, 5, 4, 1, 0, 0]

    /// The equalizer (boost) runs first and the compressor last, so boosted peaks are held down instead of clipping.
    static func options(for s: SoundSettings) -> [String] {
        var o = ["--no-video-title-show", "--no-snapshot-preview", "--no-osd", "--http-reconnect", "--audio-time-stretch",
                 "--no-play-and-pause"]   // otherwise VLCKit pauses at the end of a stream and never reports it
        guard s.isActive else { return o }
        o += compressor(s).map { "--\($0)=\($1)" }
        return o
    }

    /// Even Volume squeezes the range and lifts everything; otherwise this is only a limiter for boosted peaks.
    /// VLC caps the equalizer's boost at 8 dB. The rest is done here: a lower threshold plus make-up gain is equivalent.
    private static func compressor(_ s: SoundSettings) -> [(String, Double)] {
        let extra = max(0, s.boost - 8)
        let (threshold, ratio, knee, release, gain) = s.evenVolume ? (-26.0, 5.0, 6.0, 250.0, 14.0) : (-7.0, 20.0, 2.0, 120.0, 0.0)
        return [("compressor-rms-peak", 1), ("compressor-attack", 1.5), ("compressor-threshold", max(-30, threshold - extra)),
                ("compressor-ratio", ratio), ("compressor-knee", knee), ("compressor-release", release),
                ("compressor-makeup-gain", min(24, gain + extra))]
    }

    let player: VLCMediaPlayer
    private let events = VLCEvents()
    private let surface = NSView()
    var view: NSView { surface }
    var onEvent: ((EngineEvent) -> Void)? { didSet { events.handler = onEvent } }
    private var volume = 1.0, muted = false

    init(sound: SoundSettings, subtitleSize: Int = 100, extraOptions: [String] = []) {
        surface.wantsLayer = true
        player = VLCMediaPlayer(options: Self.options(for: sound) + ["--sub-text-scale=\(subtitleSize)"] + extraOptions)
        player.drawable = surface
        player.delegate = events
        if sound.isActive { installFilters(sound) }
    }

    /// Changes boost, dialogue and evenness while playing. Only valid if the engine was created with processing on.
    func updateSound(_ s: SoundSettings) { apply(s, install: false) }
    private func installFilters(_ s: SoundSettings) { apply(s, install: true) }

    /// libvlc has no public way to run the equalizer and compressor together, so the variables are set on VLC's audio
    /// output, a child of the player object. This relies on the bundled VLCKit 3.7.3: if you upgrade it, run the
    /// tests, which measure the resulting loudness.
    private func apply(_ s: SoundSettings, install: Bool) {
        typealias Object = UnsafeMutableRawPointer
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(Object(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
        }
        let getter = NSSelectorFromString("playerInstance")
        guard let setVar = symbol("var_SetChecked", as: (@convention(c) (Object, UnsafePointer<CChar>, Int32, UInt64) -> Int32).self),
              let varType = symbol("var_Type", as: (@convention(c) (Object, UnsafePointer<CChar>) -> Int32).self),
              let children = symbol("vlc_list_children", as: (@convention(c) (Object) -> Object?).self),
              let release = symbol("vlc_list_release", as: (@convention(c) (Object) -> Void).self),
              player.responds(to: getter), let object = player.perform(getter)?.toOpaque(), let list = children(object) else { return }
        defer { release(list) }
        let count = Int(list.load(fromByteOffset: 4, as: Int32.self))
        guard let items = list.load(fromByteOffset: 8, as: UnsafeMutablePointer<Object>?.self) else { return }
        let bands = (s.clearDialogue ? Self.dialogueCurve : [Float](repeating: 0, count: 10)).map { "\($0)" }.joined(separator: " ")

        for output in (0..<count).map({ items[$0] }) where varType(output, "audio-filter") != 0 {
            func set(_ name: String, _ value: Double) {
                if varType(output, name) != 0 { _ = setVar(output, name, 0x50, UInt64(Float(value).bitPattern)) }
            }
            func set(_ name: String, _ text: String) {
                text.withCString { _ = setVar(output, name, 0x40, UInt64(UInt(bitPattern: $0))) }   // VLC copies the text
            }
            set("equalizer-preamp", 12 + min(8, s.boost))   // VLC's equalizer is level-neutral at 12 dB, not 0
            set("equalizer-bands", bands)
            for (name, value) in Self.compressor(s) { set(name, value) }
            if install { set("audio-filter", "equalizer:compressor") }
        }
    }

    func load(_ url: URL, at start: Double) {
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=2000")
        if start > 0 { media.addOption(":start-time=\(start)") }
        player.media = media
        player.play()
    }

    var time: Double { Double(player.time.intValue) / 1000 }
    var duration: Double { Double(player.media?.length.intValue ?? 0) / 1000 }
    var hasVideo: Bool { player.hasVideoOut }

    private func tracks(_ ids: [Any], _ names: [Any], off: String?) -> [Track] {
        let list = zip(ids, names).compactMap { i, n -> Track? in
            guard let id = (i as? NSNumber)?.intValue else { return nil }
            if id == -1 { return off.map { Track(id: -1, name: $0) } }
            return Track(id: id, name: n as? String ?? "Track \(id)")
        }
        return list.contains { $0.id != -1 } ? list : []
    }
    var audioTracks: [Track] { tracks(player.audioTrackIndexes, player.audioTrackNames, off: nil) }
    var subtitleTracks: [Track] { tracks(player.videoSubTitlesIndexes, player.videoSubTitlesNames, off: "Off") }
    var audioTrack: Int { get { Int(player.currentAudioTrackIndex) } set { player.currentAudioTrackIndex = Int32(newValue) } }
    var subtitleTrack: Int { get { Int(player.currentVideoSubTitleIndex) } set { player.currentVideoSubTitleIndex = Int32(newValue) } }

    func play() { player.play() }
    func pause() { if player.isPlaying { player.pause() } }
    func seek(_ t: Double) { player.time = VLCTime(int: Int32(clamping: Int(t * 1000))) }
    /// VLC forgets the volume when its audio output opens, so the controller calls this repeatedly.
    func setVolume(_ v: Double, muted m: Bool) {
        volume = v; muted = m
        guard let a = player.audio else { return }
        let target = Int32((v * 100).rounded())
        if a.volume != target { a.volume = target }
        if a.isMuted != m { a.isMuted = m }
    }
    func setRate(_ r: Double) { player.rate = Float(r) }
    private var crop: String?, shape: String?
    func setPicture(_ mode: PictureMode, screen: CGSize) {
        let size = player.videoSize
        guard player.hasVideoOut, size.width > 0, size.height > 0, screen.width > 0, screen.height > 0 else { return }
        let part = mode.visible(video: size.width * pixelShape / size.height, screen: screen.width / screen.height)
        var newCrop: String?
        if part.width < 0.995 || part.height < 0.995 {
            // Left+top+right+bottom. VLC 3's "WxH+X+Y" form takes the offset off twice.
            let x = Int(size.width * (1 - part.width) / 2), y = Int(size.height * (1 - part.height) / 2)
            newCrop = "\(x)+\(y)+\(x)+\(y)"
        }
        let newShape = mode == .stretch ? "\(Int(screen.width)):\(Int(screen.height))" : nil
        if newCrop != crop { crop = newCrop; Self.pass(newCrop) { player.videoCropGeometry = $0 } }
        if newShape != shape { shape = newShape; Self.pass(newShape) { player.videoAspectRatio = $0 } }
    }
    private static func pass(_ text: String?, _ set: (UnsafeMutablePointer<CChar>?) -> Void) {
        let c = text.flatMap { strdup($0) }; set(c); free(c)     // VLC copies the text
    }
    /// Some videos have pixels that aren't square.
    private var pixelShape: Double {
        for case let t as [String: Any] in player.media?.tracksInformation ?? [] where t[VLCMediaTracksInformationType] as? String == VLCMediaTracksInformationTypeVideo {
            let n = (t[VLCMediaTracksInformationSourceAspectRatio] as? NSNumber)?.doubleValue ?? 0
            let d = (t[VLCMediaTracksInformationSourceAspectRatioDenominator] as? NSNumber)?.doubleValue ?? 0
            if n > 0, d > 0 { return n / d }
        }
        return 1
    }
    func setSubtitleSize(_ percent: Int) {}   // fixed when the engine is created
    func addSubtitles(_ file: URL) { player.addPlaybackSlave(file, type: .subtitle, enforce: true) }
    /// Positive shows subtitles later.
    func setSubtitleDelay(_ seconds: Double) {
        let micro = Int((seconds * 1_000_000).rounded())
        if player.currentVideoSubTitleDelay != micro { player.currentVideoSubTitleDelay = micro }
    }

    func shutdown() async {
        onEvent = nil; player.delegate = nil
        let p = player
        // Stopping can wait on the network, so it must not run on the main thread.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { p.stop(); done.resume() }
        }
        surface.removeFromSuperview()
    }
}
