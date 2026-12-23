import Combine
import SwiftUI

@main struct IPTVPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model: AppModel
    @StateObject private var player: PlayerController
    @StateObject private var windows: PlayerWindowManager
    @StateObject private var downloads: DownloadManager

    init() {
        let m = AppModel(), p = PlayerController()
        p.resolveURL = { [weak m] item, format in m?.client?.streamURL(item, liveFormat: format) }
        p.liveFormats = { [weak m] in m?.info.formats ?? ["ts"] }
        p.onProgress = { [weak m] in m?.note($0, position: $1, duration: $2) }
        p.resumePoint = { [weak m] in m?.resumePoint($0) ?? 0 }
        let d = DownloadManager()
        d.connect(account: m.$account, player: p, limit: { [weak m] in m?.info.maxConnections }) { [weak m] in m?.client?.streamURL($0, liveFormat: "ts") }
        AppDelegate.player = p; AppDelegate.downloads = d
        _downloads = StateObject(wrappedValue: d)
        _model = StateObject(wrappedValue: m)
        _player = StateObject(wrappedValue: p)
        _windows = StateObject(wrappedValue: PlayerWindowManager(player: p))
    }

    var body: some Scene {
        Window("IPTV Player", id: "library") {
            RootView().environmentObject(model).environmentObject(player).environmentObject(windows).environmentObject(downloads)
                .frame(minWidth: 860, minHeight: 540)
                .task { await model.restore() }
        }
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandMenu("Playback") {
                Button(player.isPaused ? "Play" : "Pause") { player.togglePause() }.keyboardShortcut("p").disabled(!player.isActive)
                Button("Forward 10 Seconds") { player.skip(10) }.keyboardShortcut(.rightArrow).disabled(!player.isActive || player.isLive)
                Button("Back 10 Seconds") { player.skip(-10) }.keyboardShortcut(.leftArrow).disabled(!player.isActive || player.isLive)
                Button("Next") { player.jump(1) }.keyboardShortcut("]").disabled(player.neighbour(1) == nil)
                Button("Previous") { player.jump(-1) }.keyboardShortcut("[").disabled(player.neighbour(-1) == nil)
                Divider()
                Button("Start Together (3, 2, 1)") { player.startCountdown() }.keyboardShortcut("k").disabled(!player.isActive || player.isLive)
                Button("What Did They Say?") { player.whatDidTheySay() }.keyboardShortcut("j").disabled(!player.isActive || player.isLive)
                Divider()
                Toggle("FaceTime Mode", isOn: Binding(get: { player.faceTimeMode }, set: { player.setFaceTimeMode($0) })).keyboardShortcut("t")
                Toggle("Share Mode", isOn: $player.shareMode).keyboardShortcut("s", modifiers: [.command, .shift])
                Toggle("Keep Video on Top", isOn: $windows.onTop)
                Divider()
                Button("Video Window: 720p") { windows.resize(width: 1280) }.keyboardShortcut("1").disabled(!player.isActive)
                Button("Video Window: 1080p") { windows.resize(width: 1920) }.keyboardShortcut("2").disabled(!player.isActive)
                Picker("Full-Screen Picture", selection: $windows.picture) { ForEach(PictureMode.allCases) { Text($0.name).tag($0) } }
                Button("Video Full Screen") { windows.fullScreen() }.disabled(!player.isActive)
                Divider()
                Button("Stop") { player.stop() }.keyboardShortcut(".").disabled(!player.isActive)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static weak var player: PlayerController?
    @MainActor static weak var downloads: DownloadManager?
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { MainActor.assumeIsolated { AppDelegate.player?.stop(); AppDelegate.downloads?.saveNow() } }
}
