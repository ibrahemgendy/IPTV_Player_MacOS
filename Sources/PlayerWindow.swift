import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// The video window. In Share Mode it shows only the picture, so it is safe to share on a call.
final class VideoWindow: NSWindow {
    var onKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func keyDown(with e: NSEvent) { if onKey?(e) != true { super.keyDown(with: e) } }
}

@MainActor final class OverlayModel: ObservableObject {
    @Published var visible = true
    var hovering = false     // pointer is over the controls
    var panelOpen = false    // Call Sound panel is showing
    var menuOpen = false     // any menu is showing
    var inUse: Bool { hovering || panelOpen || menuOpen || NSEvent.pressedMouseButtons != 0 }
}

private final class StageView: NSView {
    var onMove: (() -> Void)?
    var onLeave: (() -> Void)?
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); onLayout?() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { onMove?() }
    override func mouseExited(with event: NSEvent) { onLeave?() }
}

@MainActor final class PlayerWindowManager: NSObject, NSWindowDelegate, ObservableObject {
    let player: PlayerController
    let overlay = OverlayModel()
    @Published var onTop = false { didSet { window?.level = onTop ? .floating : .normal } }
    /// Only used in full screen.
    @Published var picture = PictureMode(rawValue: UserDefaults.standard.string(forKey: "picture") ?? "") ?? .fill {
        didSet { UserDefaults.standard.set(picture.rawValue, forKey: "picture"); applyPicture() }
    }
    @Published private(set) var isFull = false
    var pretendFull = false { didSet { applyPicture() } }      // lets the tests check this without taking over the screen
    private(set) var window: VideoWindow?
    var showLibrary: (() -> Void)?
    private var closing = false
    private let stage = StageView()
    private var hideTimer: Timer?
    private var bag = Set<AnyCancellable>()

    init(player: PlayerController) {
        self.player = player
        super.init()
        player.$engine.receive(on: RunLoop.main).sink { [weak self] in self?.attach($0) }.store(in: &bag)
        player.$item.receive(on: RunLoop.main).sink { [weak self] in self?.itemChanged($0) }.store(in: &bag)
        // The picture's size is only known once it plays, and live channels can change it.
        player.$position.receive(on: RunLoop.main).sink { [weak self] _ in self?.applyPicture() }.store(in: &bag)
        player.$shareMode.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.shareChanged() }.store(in: &bag)
        player.$state.receive(on: RunLoop.main).sink { [weak self] s in
            guard let self, !self.player.shareMode else { return }
            if s != .playing { self.show() } else { self.scheduleHide() }
        }.store(in: &bag)
        for (name, open) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in
                guard let self else { return }
                self.overlay.menuOpen = open
                if !open, self.overlay.visible { self.scheduleHide() }
            }.store(in: &bag)
        }
    }

    private func makeWindow() -> VideoWindow {
        let w = VideoWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.title = "Movie"        // neutral on purpose: call apps show this name in their window picker
        w.backgroundColor = .black
        w.appearance = NSAppearance(named: .darkAqua)
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentAspectRatio = NSSize(width: 16, height: 9)
        w.minSize = NSSize(width: 480, height: 270)
        w.delegate = self
        w.onKey = { [weak self] in self?.key($0) ?? false }

        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        stage.onMove = { [weak self] in guard let self, !self.player.shareMode else { return }; self.show(); self.scheduleHide() }
        stage.onLayout = { [weak self] in self?.applyPicture() }
        stage.onLeave = { [weak self] in guard let self, self.overlay.visible else { return }; self.scheduleHide(after: 1.5) }
        let host = NSHostingView(rootView: OverlayView(manager: self, overlay: overlay, player: player))
        host.sizingOptions = []
        fill(stage, with: host)
        w.contentView = stage
        w.center()
        w.setFrameAutosaveName("VideoWindow")
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { w.standardWindowButton(b)?.isHidden = !overlay.visible }
        return w
    }

    private func fill(_ parent: NSView, with child: NSView, below other: NSView? = nil) {
        child.frame = parent.bounds
        child.autoresizingMask = [.width, .height]
        if let other { parent.addSubview(child, positioned: .below, relativeTo: other) } else { parent.addSubview(child) }
    }

    private func attach(_ e: (any Engine)?) {
        guard let e else { return }
        if window == nil { window = makeWindow() }
        fill(stage, with: e.view, below: stage.subviews.last)
    }

    private func applyPicture() {
        let full = pretendFull || window?.styleMask.contains(.fullScreen) == true
        if full != isFull { DispatchQueue.main.async { self.isFull = full } }
        player.engine?.setPicture(full ? picture : .fit, screen: stage.bounds.size)
    }
    func nextPicture() {
        let all = PictureMode.allCases
        picture = all[(all.firstIndex(of: picture)! + 1) % all.count]
        player.say(isFull ? "Picture: \(picture.name)" : "Full-screen picture: \(picture.name)")
        if !player.shareMode { show(); scheduleHide() }
    }

    private func itemChanged(_ item: PlayItem?) {
        if item == nil {
            if let w = window, w.isVisible {
                // A full-screen window has to finish leaving full screen before it can be hidden.
                if w.styleMask.contains(.fullScreen) { closing = true; w.toggleFullScreen(nil) } else { w.orderOut(nil) }
            }
            return
        }
        closing = false
        if window == nil { window = makeWindow() }
        if window?.isVisible == false {
            window?.level = onTop ? .floating : .normal
            window?.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: overlay

    func show() {
        overlay.visible = true
        setButtons(hidden: false)
    }
    func hide() {
        hideTimer?.invalidate()
        overlay.hovering = false
        guard player.shareMode || player.state == .playing else { return }
        overlay.visible = false
        setButtons(hidden: true)
    }
    /// Hides the controls after a quiet moment, but never while they are being used.
    func scheduleHide(after delay: Double = 4) {
        hideTimer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.overlay.inUse { self.scheduleHide(); return }
                self.hide()
                if let w = self.window, w.isKeyWindow, w.frame.contains(NSEvent.mouseLocation) { NSCursor.setHiddenUntilMouseMoves(true) }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        hideTimer = t
    }
    private func setButtons(hidden: Bool) {
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window?.standardWindowButton(b)?.isHidden = hidden }
    }
    private func shareChanged() { if player.shareMode { hide() } else { show(); scheduleHide() } }

    /// A click in Share Mode brings the controls up for a moment, as a way back when only this window is visible.
    func clicked() {
        if overlay.visible { hide() } else { show(); scheduleHide() }
    }

    // MARK: window

    func resize(width: CGFloat) {
        guard let w = window else { return }
        if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil); return }
        let area = (w.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: width, height: width * 9 / 16)
        let fit = min(width, area.width, area.height * 16 / 9).rounded(.down)
        let size = NSSize(width: fit, height: (fit * 9 / 16).rounded())
        w.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height),
                   display: true, animate: true)
    }
    func fullScreen() { window?.toggleFullScreen(nil) }
    func bringForward() { window?.makeKeyAndOrderFront(nil) }
    func windowWillClose(_ n: Notification) { player.stop() }
    func windowDidExitFullScreen(_ n: Notification) {
        if closing, player.item == nil { window?.orderOut(nil); showLibrary?() }
        closing = false
    }
    /// Ends the movie, keeping its place, and returns to the library.
    func back() {
        player.stop()
        showLibrary?()
    }

    private func key(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch e.keyCode {
        case 49: player.togglePause()
        case 123: player.skip(e.modifierFlags.contains(.shift) ? -60 : -10)
        case 124: player.skip(e.modifierFlags.contains(.shift) ? 60 : 10)
        case 126: player.changeVolume(0.05)
        case 125: player.changeVolume(-0.05)
        case 53: if window?.styleMask.contains(.fullScreen) == true { fullScreen() } else { return false }
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "f": fullScreen()
            case "m": player.muted.toggle()
            case "z": nextPicture()
            case "n": player.jump(1)
            case "p": player.jump(-1)
            case "s": player.shareMode.toggle()
            case "b": back()
            case "w": player.whatDidTheySay()
            case "c": player.startCountdown()
            case "g": player.setSubtitleDelay(player.subtitleDelay - 0.25)
            case "h": player.setSubtitleDelay(player.subtitleDelay + 0.25)
            default: return false
            }
        }
        return true
    }
}

// MARK: - Overlay

struct OverlayView: View {
    let manager: PlayerWindowManager
    @ObservedObject var overlay: OverlayModel
    @ObservedObject var player: PlayerController

    var body: some View {
        ZStack {
            Color.black.opacity(0.001)
                .onTapGesture(count: 2) { manager.fullScreen() }
                .onTapGesture { manager.clicked() }
            status
            if let n = player.countdown {
                // Shown in Share Mode too: your friend should see it.
                VStack(spacing: 4) {
                    Text("Starting in").font(.title2.weight(.semibold))
                    Text("\(n)").font(.system(size: 150, weight: .bold, design: .rounded)).contentTransition(.numericText(countsDown: true))
                }
                .foregroundStyle(.white).padding(.horizontal, 60).padding(.vertical, 24)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 28))
                .animation(.easeOut(duration: 0.25), value: n)
                .allowsHitTesting(false)
            }
            if overlay.visible {
                VStack {
                    HStack {
                        Button { manager.back() } label: {
                            Label("Back", systemImage: "chevron.left").font(.headline)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule()).contentShape(Capsule())
                        }
                        .buttonStyle(.plain).help("Back to the library (B)").onHover { overlay.hovering = $0 }
                        Spacer()
                    }.padding(.leading, 18).padding(.top, 42)
                    Spacer()
                    TransportBar(player: player, manager: manager, inVideoWindow: true)
                        .padding(14)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .onHover { overlay.hovering = $0 }
                        .frame(maxWidth: 860)
                        .padding(18)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: overlay.visible)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }

    @ViewBuilder private var status: some View {
        switch player.state {
        case .opening, .buffering, .reconnecting:
            // In Share Mode the details stay in the library window.
            VStack(spacing: 10) {
                ProgressView().controlSize(.large)
                if player.state == .reconnecting, !player.shareMode { Text("Reconnecting…").foregroundStyle(.white) }
            }
            .allowsHitTesting(false)
        case .failed(let message) where !player.shareMode:
            VStack(spacing: 12) {
                Text(message).foregroundStyle(.white).multilineTextAlignment(.center)
                Button("Try Again") { player.retry() }
            }.padding(40)
        case .finished:
            if !player.shareMode { Button("Play Again") { player.togglePause() }.controlSize(.large) }
        default: EmptyView()
        }
    }
}

// MARK: - Transport

/// Used both over the video and along the bottom of the library window.
struct TransportBar: View {
    @ObservedObject var player: PlayerController
    @ObservedObject var manager: PlayerWindowManager
    var inVideoWindow: Bool
    @State private var dragging: Double?
    @State private var showSound = false
    @State private var showSubtitles = false

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(player.item?.title ?? "").font(.headline).lineLimit(1)
                    if let s = statusText { Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if !player.isLive {
                    icon("timer", "Start Together: 3, 2, 1 (C)") { player.startCountdown() }
                    icon("text.bubble", "What Did They Say? (W)") { player.whatDidTheySay() }
                        .foregroundStyle(player.isReplaying ? Color.green : Color.primary)
                }
                icon("captions.bubble", "Subtitles") { showSubtitles.toggle() }
                    .popover(isPresented: $showSubtitles, arrowEdge: .top) { SubtitlePanel(player: player) }
                    .onChange(of: showSubtitles) { _, open in panelChanged(open) }
                faceTimeButton
                optionsMenu
                if let apple = player.engine as? AppleEngine {
                    AirPlayButton(player: apple.player).frame(width: 24, height: 22).help("AirPlay")
                    if let pip = apple.pip {
                        icon("pip.enter", "Picture in Picture") {
                            pip.isPictureInPictureActive ? pip.stopPictureInPicture() : pip.startPictureInPicture()
                        }
                    }
                }
                if inVideoWindow, manager.isFull {
                    Menu { Picker("Picture (Z)", selection: $manager.picture) { ForEach(PictureMode.allCases) { Text($0.name).tag($0) } }.pickerStyle(.inline) }
                    label: { Image(systemName: "aspectratio") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26)
                        .help("Picture: \(manager.picture.name) (Z)").accessibilityLabel("Picture size")
                }
                if inVideoWindow { icon("arrow.up.left.and.arrow.down.right", "Full Screen (F)") { manager.fullScreen() } }
                else {
                    icon("macwindow", "Show Video Window") { manager.bringForward() }
                    icon("xmark", "Stop") { player.stop() }
                }
            }
            HStack(spacing: 12) {
                if !player.queue.isEmpty { icon("backward.end.fill", "Previous (P)") { player.jump(-1) }.disabled(player.neighbour(-1) == nil) }
                if !player.isLive { icon("gobackward.10", "Back 10 Seconds (←)") { player.skip(-10) } }
                icon(player.isPaused || player.state == .finished ? "play.fill" : "pause.fill", "Play or Pause (Space)") { player.togglePause() }
                    .font(.title2)
                if !player.isLive { icon("goforward.10", "Forward 10 Seconds (→)") { player.skip(10) } }
                if !player.queue.isEmpty { icon("forward.end.fill", "Next (N)") { player.jump(1) }.disabled(player.neighbour(1) == nil) }

                if player.isLive {
                    Text("LIVE").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2)
                        .background(.red, in: Capsule()).foregroundStyle(.white)
                    Spacer()
                } else {
                    Text(clockText(dragging ?? player.position)).monospacedDigit().font(.caption)
                    Slider(value: Binding(get: { min(dragging ?? player.position, max(player.duration, 1)) }, set: { dragging = $0 }),
                           in: 0...max(player.duration, 1)) { editing in
                        if !editing, let d = dragging { player.seek(to: d); dragging = nil }
                    }
                    .disabled(player.duration <= 0).controlSize(.small).accessibilityLabel("Position")
                    Text(clockText(player.duration)).monospacedDigit().font(.caption)
                }
                icon(player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", "Mute (M)") { player.muted.toggle() }
                Slider(value: $player.volume, in: 0...1).frame(width: 90).controlSize(.small).accessibilityLabel("Volume")
            }
        }
        .buttonStyle(.borderless)
    }

    private func panelChanged(_ open: Bool) {
        guard inVideoWindow else { return }
        manager.overlay.panelOpen = open
        if !open { manager.scheduleHide() }
    }

    private var statusText: String? {
        if let n = player.notice { return n }
        switch player.state {
        case .opening: return "Opening…"
        case .buffering: return "Buffering…"
        case .reconnecting: return "Reconnecting…"
        case .failed(let m): return m
        case .finished: return "Finished"
        default: return player.item?.subtitle
        }
    }

    private func icon(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).frame(minWidth: 22, minHeight: 22).contentShape(Rectangle()) }
            .help(label).accessibilityLabel(label)
    }

    private var faceTimeButton: some View {
        HStack(spacing: 4) {
            Button { player.setFaceTimeMode(!player.faceTimeMode) } label: {
                Label("FaceTime Mode", systemImage: player.faceTimeMode ? "video.fill" : "video")
                    .font(.callout.weight(.medium)).padding(.horizontal, 9).padding(.vertical, 4)
                    .background(player.faceTimeMode ? Color.green : Color.secondary.opacity(0.2), in: Capsule())
                    .foregroundStyle(player.faceTimeMode ? Color.black : Color.primary)
            }
            .help("Clean video window with louder, clearer sound for calls")
            icon("slider.horizontal.3", "Call Sound") { showSound.toggle() }
                .popover(isPresented: $showSound, arrowEdge: .top) { SoundPanel(player: player) }
                .onChange(of: showSound) { _, open in panelChanged(open) }
        }
    }

    private var optionsMenu: some View {
        Menu {
            Toggle("Share Mode (S)", isOn: $player.shareMode)
            Toggle("Keep Video on Top", isOn: $manager.onTop)
            Menu("Window Size") {
                Button("720p") { manager.resize(width: 1280) }
                Button("1080p") { manager.resize(width: 1920) }
            }
            Divider()
            if player.audioTracks.count > 1 {
                Picker("Audio", selection: Binding(get: { player.audioTrack }, set: { player.selectAudio($0) })) {
                    ForEach(player.audioTracks) { Text($0.name).tag($0.id) }
                }
            }
            if !player.isLive {
                Picker("Speed", selection: $player.rate) {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { Text("\($0.formatted())×").tag($0) }
                }
            }
            Toggle("Autoplay Next Episode", isOn: $player.autoplayNext)
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26)
        .help("Audio, Speed and Window").accessibilityLabel("Audio, speed and window options")
    }
}

struct SoundPanel: View {
    @ObservedObject var player: PlayerController
    @State private var boost = 0.0

    private func set(_ change: (inout SoundSettings) -> Void) { var s = player.sound; change(&s); player.setSound(s) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Call Sound").font(.headline)
            VStack(alignment: .leading, spacing: 2) {
                HStack { Text("Call Boost"); Spacer(); Text(boost == 0 ? "Off" : "+\(Int(boost)) dB").monospacedDigit().foregroundStyle(.secondary) }
                Slider(value: $boost, in: 0...18, step: 1) { editing in if !editing { set { $0.boost = boost } } }
                    .accessibilityLabel("Call Boost")
            }
            Toggle("Even Volume", isOn: Binding(get: { player.sound.evenVolume }, set: { v in set { $0.evenVolume = v } }))
            Toggle("Clear Dialogue", isOn: Binding(get: { player.sound.clearDialogue }, set: { v in set { $0.clearDialogue = v } }))
            Text("Changes apply as you listen. Turning the first one on, or the last one off, briefly reopens the video.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Text("If your friend hears a muffled movie, both of you should wear headphones and set Mic Mode to Voice Isolation in FaceTime.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 300)
        .onAppear { boost = player.sound.boost }
        .onChange(of: player.sound.boost) { _, v in boost = v }
    }
}

struct SubtitlePanel: View {
    @ObservedObject var player: PlayerController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Subtitles").font(.headline)
            if player.subtitleTracks.isEmpty {
                Text("None included with this title.").font(.callout).foregroundStyle(.secondary)
            } else {
                Picker("Show", selection: Binding(get: { player.subtitleTrack }, set: { player.selectSubtitle($0) })) {
                    ForEach(player.subtitleTracks) { Text($0.name).tag($0.id) }
                }
            }
            HStack {
                Button("Load File…", action: choose)
                if let f = player.subtitleFile { Text(f).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Divider()
            Picker("Size", selection: Binding(get: { player.subtitleSize }, set: { player.setSubtitleSize($0) })) {
                Text("S").tag(75); Text("M").tag(100); Text("L").tag(130); Text("XL").tag(165)
            }.pickerStyle(.segmented)
            HStack {
                Text("Timing"); Spacer()
                Button("Earlier") { player.setSubtitleDelay(player.subtitleDelay - 0.25) }.help("Earlier (G)")
                Text(player.subtitleDelay == 0 ? "0 s" : String(format: "%+.2f s", player.subtitleDelay)).monospacedDigit().frame(width: 62)
                Button("Later") { player.setSubtitleDelay(player.subtitleDelay + 0.25) }.help("Later (H)")
            }
            if player.subtitleDelay != 0 { Button("Reset Timing") { player.setSubtitleDelay(0) } }
            Text("Changing the size may briefly reopen the video.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(width: 320)
    }

    private func choose() {
        let p = NSOpenPanel()
        p.allowedContentTypes = PlayerController.subtitleTypes.compactMap { UTType(filenameExtension: $0) }
        p.message = "Choose a subtitle file (SRT, VTT, ASS, SSA or SUB)"
        p.begin { if $0 == .OK, let u = p.url { player.loadSubtitles(u) } }
    }
}

struct AirPlayButton: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView(); v.isRoutePickerButtonBordered = false; v.player = player; return v
    }
    func updateNSView(_ v: AVRoutePickerView, context: Context) { v.player = player }
}
