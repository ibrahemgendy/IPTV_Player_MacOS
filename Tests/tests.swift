// Usage: tests SCENARIO PORT SCRATCH_DIR. Drives the real client, player and video window against fake_server.py.
import AppKit
import SwiftUI
import VLCKit

var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok    \(what)" : "  FAIL  \(what)"); if !ok { failures += 1 } }

@main struct Tests {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let a = CommandLine.arguments
            await Run(port: a[2], scratch: a[3]).run(a[1])
            print(failures == 0 ? "PASS \(a[1])" : "FAILED \(a[1]) (\(failures))"); exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }
}

@MainActor final class Run {
    let port: String, scratch: String, account: Account, client: XtreamClient
    let model = AppModel(), player = PlayerController(), downloads = DownloadManager()
    lazy var windows = PlayerWindowManager(player: player)
    init(port: String, scratch: String) {
        self.port = port; self.scratch = scratch
        account = Account.make(server: "127.0.0.1:\(port)/", username: "demo", password: "p+s/1 &x")!
        client = XtreamClient(account)
        UserData.folder = URL(fileURLWithPath: scratch).appendingPathComponent("data-\(port)")
        try? FileManager.default.removeItem(at: UserData.folder)
        player.muted = true; model.account = account
        player.resolveURL = { [client] in client.streamURL($0, liveFormat: $1) }
        player.onProgress = { [model] in model.note($0, position: $1, duration: $2) }
        DownloadManager.folder = URL(fileURLWithPath: scratch).appendingPathComponent("movies-\(port)")
        try? FileManager.default.removeItem(at: DownloadManager.folder)
        DownloadManager.delayScale = 0.05
        player.resumePoint = { [model] in model.resumePoint($0) }
    }
    func until(_ s: Double, _ f: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if f() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
        return f()
    }
    func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    func stats() async -> [String: Any] {
        let (d, _) = try! await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/stats")!)
        return try! JSONSerialization.jsonObject(with: d) as! [String: Any]
    }
    func movie(_ id: Int, _ ext: String) -> PlayItem { PlayItem(Movie(id: id, name: "Film \(id)", icon: nil, categoryID: "1", ext: ext, rating: nil)) }
    func channel(_ id: Int) -> PlayItem { PlayItem(Channel(id: id, name: "Channel \(id)", icon: nil, categoryID: "1")) }
    func onePeak(_ what: String) async { let p = await stats()["peak"] as! Int; check(p <= 1, "\(what): never more than one stream open (peak \(p))"); if p > 1 { print((await stats()["requests"] as! [String]).joined(separator: "\n")) } }

    func run(_ name: String) async {
        UserDefaults.standard.removeObject(forKey: "picture")
        _ = windows
        switch name {
        case "api": await api()
        case "mp4": await mp4()
        case "mkv": await mkv()
        case "live": await live()
        case "livets": await liveTS()
        case "fallback": await fallback()
        case "episodes": await episodes()
        case "share": await share()
        case "ui": await ui()
        case "picture": await picture()
        case "cats": await cats()
        case "limits": await limits()
        case "dl": await dl()
        case "dlplay": await dlplay()
        case "strict": await strict()
        case "subs": await subs()
        case "night": await night()
        case "zoomsub":
            player.play(movie(6, "mp4"), from: 5); _ = await until(12) { self.player.state == .playing && self.player.subtitleTracks.count > 1 }
            player.selectSubtitle(player.subtitleTracks.last!.id); player.shareMode = true; windows.picture = .zoom; windows.pretendFull = true
            let w = windows.window!; w.contentAspectRatio = NSSize(width: 16, height: 10); w.setFrame(NSRect(x: 60, y: 60, width: 960, height: 600), display: true)
            for i in 0..<6 { await wait(1.3); snap("zs\(i)") }
        case "subtrace":
            player.play(movie(6, "mp4"), from: 10); _ = await until(10) { self.player.subtitleTracks.count > 1 }
            print("apple", player.subtitleTracks); player.selectSubtitle(player.subtitleTracks.last!.id); await wait(1); player.setFaceTimeMode(true)
            for i in 0..<10 { await wait(0.7); let v = player.engine as? VLCEngine
                print(i, player.state, player.position, v?.player.videoSubTitlesIndexes as Any, v?.player.videoSubTitlesNames as Any, v?.player.currentVideoSubTitleIndex as Any, "shown", player.subtitleTrack) }
            if let v = player.engine as? VLCEngine, let l = v.subtitleTracks.last { v.subtitleTrack = l.id; await wait(1); print("direct", v.subtitleTrack) }
        case "trace":
            player.liveFormats = { ["ts"] }; player.play(channel(2))
            for i in 0..<28 { await wait(1); let v = player.engine as? VLCEngine
                print(i, player.state, player.position, "engine", v?.time ?? -1, "vlc", v?.player.state.rawValue ?? -1, "conns", (await stats()["requests"] as! [String]).count) }
        default: await capture(name)
        }
        player.stop(); await wait(0.5)
    }

    func api() async {
        let link = Account.make(server: "http://h.example:80/get.php?username=u&password=p&type=m3u", username: "", password: "")
        check(link == Account(server: "http://h.example:80", username: "u", password: "p"), "a pasted playlist link is understood")
        check(Account.make(server: "ftp://x", username: "u", password: "p") == nil && Account.make(server: "h", username: "", password: "") == nil, "bad input is refused")
        do { _ = try await XtreamClient(Account(server: account.server, username: "demo", password: "wrong")).login(); check(false, "wrong password refused") }
        catch { check(error.localizedDescription.contains("password") && !error.localizedDescription.contains("wrong"), "wrong password refused") }
        let ok = await model.connect(account, remember: false)
        check(ok && model.error == nil, "signs in with special characters in the password")
        check(model.channels.count == 40 && model.movies.count == 65 && model.series.count == 1, "loads channels, movies and series")
        check(model.liveCategories.count == 2 && model.info.maxConnections == 1, "loads categories and account limits")
        await model.loadGuide(3); let (n, x) = model.nowNext(3)
        check(n?.title == "Evening News" && x?.title == "Late Film", "guide shows now and next")
        let s = try? await client.seriesInfo(9)
        check(s?.1.map(\.season) == [1, 1, 2] && s?.1.last?.id == 23, "episodes are read in order")
        let i = movie(1, "mp4")
        model.note(i, position: 30, duration: 60); model.toggleFavorite("movie:1")
        let saved = UserData.load(for: account)
        check(saved.favorites == ["movie:1"] && saved.history.first?.position == 30 && model.resumePoint(i) == 27, "favorites and resume point are saved")
        let raw = (try? String(contentsOf: UserData.file(for: account), encoding: .utf8)) ?? ""
        check(!raw.contains("p+s") && !raw.contains("127.0.0.1"), "saved library holds no login or server address")
        let bad = AppModel(); let r = await bad.connect(Account(server: "http://127.0.0.1:1", username: "a", password: "b"), remember: true)
        check(!r && bad.error != nil && bad.account == nil, "unreachable server gives an error")
    }

    func mp4() async {
        player.play(movie(1, "mp4"))
        check(await until(12) { self.player.state == .playing }, "MP4 plays"); check(player.usesApplePlayer, "in Apple's player")
        check(abs(player.duration - 60) < 1, "length is right"); check(player.engine?.hasVideo == true, "has a picture")
        player.seek(to: 30); check(await until(6) { self.player.position > 30.5 && self.player.position < 36 }, "seeks")
        player.togglePause(); let p = player.position; await wait(1.5); check(abs(player.position - p) < 0.6 && player.state == .paused, "pauses")
        player.togglePause(); check(await until(4) { self.player.position > p + 1 }, "resumes")
        let before = player.position
        player.setFaceTimeMode(true)
        check(await until(12) { self.player.state == .playing && self.player.engine is VLCEngine && self.player.position > before }, "FaceTime mode moves to the boosted engine")
        check(player.position - before < 8, "and keeps your place (\(Int(before))s, now \(Int(player.position))s)")
        check(player.faceTimeMode && player.shareMode, "Share Mode comes on with it")
        var s = player.sound; s.boost = 12; let same = player.engine as? VLCEngine
        player.setSound(s); check(same != nil && same === player.engine as? VLCEngine, "changing the boost doesn't interrupt the movie")
        let log = await stats()["requests"] as! [String]
        check(!log.filter { $0.contains("bytes=0- [") }.contains { !$0.contains("[open 1 ") }, "the old stream closes before the new one opens")
        player.stop(); check(await until(2) { self.windows.window?.isVisible == false }, "stopping closes the video window")
        check((model.record(movie(1, "mp4"))?.position ?? 0) > 20, "place is remembered")
    }

    func mkv() async {
        player.play(movie(2, "mkv"), from: 25)
        check(await until(12) { self.player.state == .playing }, "MKV plays"); check(player.engine is VLCEngine, "in the VLC engine")
        check(player.position > 22 && player.position < 32, "starts at the resume point (\(player.position))")
        check(await until(3) { self.player.audioTracks.count == 1 }, "lists audio tracks")
        player.seek(to: 45); check(await until(6) { self.player.position > 45.5 && self.player.position < 52 }, "seeks")
        player.togglePause(); await wait(0.5); let p = player.position; await wait(1.5); check(abs(player.position - p) < 0.6, "pauses")
        player.togglePause(); check(await until(4) { self.player.position > p + 1 }, "resumes"); await onePeak("MKV")
        player.seek(to: 56); check(await until(12) { self.player.state == .finished }, "reaches the end and stops (\(player.state))")
        player.play(movie(4, "mkv"), from: 0)
        check(await until(12) { self.player.state == .playing }, "a stream that will drop starts")
        check(await until(45) { self.player.position > 32 }, "it reconnects and carries on (\(Int(player.position))s, \(player.state))")
    }

    func live() async {
        player.play(channel(1), queue: [channel(1), channel(3), channel(5)])
        check(await until(15) { self.player.state == .playing }, "live HLS plays"); check(player.usesApplePlayer, "in Apple's player")
        await wait(10); check(player.state == .playing, "still playing after 10 s"); check(player.engine?.hasVideo == true, "has a picture")
        player.jump(1); check(player.item?.streamID == 3, "next channel"); check(await until(15) { self.player.state == .playing }, "next channel plays")
        player.setFaceTimeMode(true)
        check(await until(15) { self.player.state == .playing && self.player.engine is VLCEngine }, "FaceTime mode works on live TV"); await wait(3); await onePeak("live")
    }

    func liveTS() async {
        player.liveFormats = { ["ts"] }
        player.play(channel(2)); check(await until(15) { self.player.state == .playing }, "live TS plays")
        await wait(18); let n = (await stats()["requests"] as! [String]).filter { $0.hasPrefix("live/2") }.count
        check(n >= 2, "the server drops it and it reconnects by itself (\(n) connections)")
        let p = player.position; await wait(3); check(player.state == .playing && player.position != p, "and keeps playing")
    }

    func fallback() async {
        player.play(movie(3, "mp4"))
        check(await until(30) { self.player.state == .playing && self.player.engine is VLCEngine }, "a mislabelled file falls back to VLC")
        player.play(movie(5, "mkv"))
        check(await until(30) { if case .failed = self.player.state { return true }; return false }, "a missing film ends in a clear error (\(player.state))")
    }

    func episodes() async {
        let s = Series(id: 9, name: "Show", icon: nil, categoryID: "1", plot: nil, rating: nil)
        let q = (try! await client.seriesInfo(9)).1.map { PlayItem($0, of: s) }
        player.play(q[0], queue: q); check(await until(10) { self.player.state == .playing }, "episode 1 plays")
        check(await until(15) { self.player.item?.streamID == 22 && self.player.state == .playing }, "episode 2 starts by itself")
        check((model.record(q[0])?.progress ?? 0) >= 0.95, "episode 1 is marked watched")
        player.jump(1); check(await until(15) { self.player.state == .finished }, "the last episode finishes (\(player.state))")
        player.togglePause(); check(await until(10) { self.player.state == .playing }, "and can be played again")
    }

    /// Colour at a point of the video window, given as fractions from the top left.
    func colour(_ x: Double, _ y: Double, _ shot: NSBitmapImageRep) -> String {
        let c = shot.colorAt(x: Int(Double(shot.pixelsWide) * x), y: Int(Double(shot.pixelsHigh) * y))!.usingColorSpace(.sRGB)!
        let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
        return r + g + b < 0.2 ? "black" : g > b + 0.2 && g > r + 0.2 ? "edge" : "picture"
    }
    func picture() async {
        check(windows.picture == .fill, "fills the screen unless told otherwise")
        for (engine, faceTime) in [("Apple", false), ("VLC", true)] {
            player.setFaceTimeMode(faceTime)
            for (name, id) in [("wide", 13), ("bars", 14), ("16:9", 1)] {
                player.play(movie(id, "mp4"), from: 2); check(await until(12) { self.player.state == .playing }, "\(engine) \(name) plays")
                player.shareMode = true     // no controls in the way
                let w = windows.window!; w.contentAspectRatio = NSSize(width: 16, height: 10); w.setFrame(NSRect(x: 60, y: 60, width: 960, height: 600), display: true)
                for (mode, top, side) in [(PictureMode.fit, "black", name == "16:9" ? "picture" : "edge"), (.fill, name == "bars" ? "black" : "picture", name == "bars" ? "black" : "picture"), (.zoom, "picture", "picture"), (.stretch, name == "bars" ? "black" : "picture", name == "16:9" ? "picture" : "edge")] {
                    windows.pretendFull = true; windows.picture = mode; await wait(0.9)
                    let f = "pic-\(engine)-\(name.replacingOccurrences(of: ":", with: "x"))-\(mode.rawValue)"; snap(f)
                    let s = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: "\(scratch)/\(f).png")))!
                    let t = colour(0.3, 0.02, s), b = colour(0.3, 0.98, s), l = colour(0.008, 0.5, s), r = colour(0.992, 0.5, s)
                    let sideOK = name == "bars" && mode == .fill ? true : l == side && r == side
                    check(t == top && b == top && sideOK, "\(engine) \(name) \(mode.rawValue): top \(t), bottom \(b), sides \(l) \(r)")
                }
                windows.picture = .fill; windows.pretendFull = false; await wait(0.8); snap("pic-win")
                let s = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: "\(scratch)/pic-win.png")))!
                check(colour(0.3, 0.02, s) == "black", "\(engine) \(name): in a window the whole picture shows"); player.shareMode = false
            }
            // Subtitles must stay on screen when the sides are cut off.
            player.play(movie(6, "mp4"), from: 5); _ = await until(12) { self.player.state == .playing && self.player.subtitleTracks.count > 1 }
            if let t = player.subtitleTracks.last { player.selectSubtitle(t.id) }
            player.shareMode = true
            for m in [PictureMode.fill, .zoom] { windows.picture = m; windows.pretendFull = true; await wait(1.5); snap("pic-sub-\(engine)-\(m.rawValue)") }
            windows.pretendFull = false; player.shareMode = false
            if !faceTime {      // going back to the normal size used to crash
                for p in [165, 100, 130, 100] { player.setSubtitleSize(p); await wait(0.6) }
                let at = player.position; await wait(1); check(player.state == .playing && player.position > at, "subtitle size can go back to normal while playing")
            }
        }
        windows.picture = .fit; windows.nextPicture(); check(windows.picture == .fill && UserDefaults.standard.string(forKey: "picture") == "fill", "Z moves to the next one and it is remembered")
    }
    func ui() async {
        func shot<V: View>(_ name: String, _ v: V, _ size: NSSize = NSSize(width: 1120, height: 720)) async {
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: v.environmentObject(model).environmentObject(player).environmentObject(windows).environmentObject(downloads))
            w.setContentSize(size); w.center(); w.makeKeyAndOrderFront(nil); await wait(2.2); snap(name, w); w.orderOut(nil)
        }
        model.account = nil; await shot("ui-login", RootView())
        check(await model.connect(account, remember: false), "signs in")
        model.note(movie(1, "mp4"), position: 25, duration: 60); model.toggleFavorite("movie:2"); model.toggleFavorite("live:3")
        await shot("ui-home", RootView()); await shot("ui-live", RootView(section: .live)); await shot("ui-movies", RootView(section: .movies))
        await shot("ui-favorites", RootView(section: .favorites))
        await shot("ui-movie", DetailSheet(detail: .movie(model.movies.first { $0.id == 1 }!)), NSSize(width: 680, height: 320))
        await shot("ui-series", DetailSheet(detail: .series(model.series[0])), NSSize(width: 680, height: 620))
        player.play(movie(2, "mkv")); _ = await until(10) { self.player.state == .playing }
        player.setFaceTimeMode(true); _ = await until(10) { self.player.state == .playing }
        await shot("ui-facetime", RootView(section: .movies)); await shot("ui-sound", SoundPanel(player: player), NSSize(width: 300, height: 330))
    }
    func snap(_ name: String, _ window: NSWindow? = nil) {
        guard let w = window ?? windows.window else { return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l\(w.windowNumber)", "\(scratch)/\(name).png"]
        try? p.run(); p.waitUntilExit()
    }
    var original: Data { try! Data(contentsOf: URL(fileURLWithPath: scratch).deletingLastPathComponent().appendingPathComponent("media/film.mp4")) }
    func same(_ i: PlayItem, _ m: DownloadManager) -> Bool { m.localFile(i).flatMap { try? Data(contentsOf: $0) } == original }
    func streams() async -> [String] { await stats()["requests"] as! [String] }
    func dl() async {
        let d = downloads; d.resolveURL = { [client] in client.streamURL($0, liveFormat: "ts") }; d.activate(account)
        let odd = PlayItem(Movie(id: 8, name: "../What? A/B: \"Film\"", icon: nil, categoryID: "1", ext: "mp4", rating: nil))
        d.add([odd]); check(d.find(odd.id)?.fileName.contains("/") == false && d.find(odd.id)?.fileName.hasPrefix(".") == false, "odd titles make safe file names (\(d.find(odd.id)!.fileName))")
        check(await until(15) { d.find(odd.id)?.state == .done }, "a download cut off twice still finishes (\(d.find(odd.id)!.state))"); check(same(odd, d), "and the file is identical to the original")
        d.add([movie(9, "mp4")]); check(await until(3) { d.note?.contains("limiting") == true }, "waits when the provider is limiting")
        check(await until(15) { d.find("movie:9")?.state == .done } && same(movie(9, "mp4"), d), "then finishes")
        d.add([movie(10, "mp4")]); check(await until(15) { d.find("movie:10")?.state == .done } && same(movie(10, "mp4"), d), "a server without resume support starts over correctly")
        d.add([movie(11, "mp4")]); check(await until(5) { if case .failed = d.find("movie:11")?.state { return true }; return false }, "a web page is refused, not saved as a movie")
        d.add([movie(12, "mp4")]); check(await until(15) { d.find("movie:12")?.state == .done } && Transfer.size(d.file(d.find("movie:12")!)) == 500_000, "a file that changed on the server starts fresh")
        let slow = movie(7, "mp4"); d.add([slow, movie(1, "mp4")])
        check(await until(4) { (d.find(slow.id)?.bytes ?? 0) > 150_000 }, "a slow one makes progress"); check(d.find("movie:1")?.state == .queued, "one at a time")
        d.pause(slow.id); check(await until(6) { d.find("movie:1")?.state == .done }, "pausing lets the next one go"); let kept = d.find(slow.id)!.bytes
        check(kept > 150_000 && d.find(slow.id)?.state == .paused, "and keeps what it had (\(kept) bytes)")
        d.resume(slow.id); check(await until(4) { (d.find(slow.id)?.bytes ?? 0) > kept + 60_000 }, "resumes")
        d.activate(nil); await wait(1)      // the app is closed part-way
        let again = DownloadManager(); again.resolveURL = d.resolveURL; again.activate(account)
        check(again.list.count == 7, "the list is remembered (\(again.list.count))")
        check(await until(15) { again.find(slow.id)?.state == .done } && same(slow, again), "a download continues after reopening the app")
        check(await streams().filter { $0.hasPrefix("movie/7") && $0.contains("bytes=") }.count >= 2, "from where it stopped")
        again.remove("movie:9"); check(again.find("movie:9") == nil && again.localFile(movie(9, "mp4")) == nil, "deleting removes it")
        let text = (try? FileManager.default.contentsOfDirectory(at: UserData.folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "downloads" }.map { try String(contentsOf: $0, encoding: .utf8) }.joined()) ?? "p+s"
        check(!text.contains("p+s") && !text.contains("127.0.0.1"), "the saved list holds no login or address")
        await onePeak("downloads")
    }
    func dlplay() async {
        let d = downloads, slow = movie(7, "mp4"), m = movie(1, "mp4")
        d.connect(account: model.$account, player: player, limit: { 1 }) { [client] in client.streamURL($0, liveFormat: "ts") }; await wait(0.3)
        d.add([m]); check(await until(8) { d.localFile(m) != nil }, "downloads a movie")
        d.add([slow]); check(await until(4) { (d.find(slow.id)?.bytes ?? 0) > 60_000 }, "another is downloading")
        player.play(m, from: 5); check(await until(8) { self.player.state == .playing }, "the downloaded movie plays"); check(d.find(slow.id)?.state == .downloading, "without stopping the download")
        check(!(await streams().contains { $0.hasPrefix("movie/1") && $0.contains("bytes=0-1 ") }), "and without using the server")
        player.play(movie(2, "mkv")); check(await until(8) { self.player.state == .playing }, "streaming something else plays")
        check(d.find(slow.id)?.state == .queued && d.note?.contains("stream") == true, "and the download steps aside")
        // VLC itself overlaps its own requests for a few milliseconds, so only the handover is checked.
        check(await streams().first { $0.hasPrefix("movie/2") }?.contains("[open 1 ") == true, "its connection is closed before the stream opens")
        await wait(2.5); check(d.find(slow.id)?.state == .queued, "for as long as it plays")
        player.stop(); check(await until(12) { d.find(slow.id)?.state == .done } && same(slow, d), "then carries on by itself and finishes")
        check(await streams().filter { $0.hasPrefix("download/7") }.allSatisfy { $0.contains("[open 1]") }, "after the stream has closed")
        player.resolveURL = { _, _ in nil }     // no server at all
        player.play(slow, from: 10); check(await until(8) { self.player.state == .playing && self.player.usesApplePlayer }, "plays with no server")
        player.setFaceTimeMode(true); check(await until(8) { self.player.state == .playing && self.player.engine is VLCEngine }, "and in FaceTime mode")
        player.stop(); d.resolveURL = { [client] in client.streamURL($0, liveFormat: "ts") }
        d.add([movie(11, "mp4")]); d.add([PlayItem(Movie(id: 8, name: "Half Way", icon: nil, categoryID: "1", ext: "mp4", rating: nil))]); await wait(4); d.pause("movie:8")
        _ = await model.connect(account, remember: false)
        for (n, v, size) in [("dl-list", AnyView(RootView(section: .downloads)), NSSize(width: 1000, height: 560)), ("dl-movie", AnyView(DetailSheet(detail: .movie(model.movies.first { $0.id == 2 }!))), NSSize(width: 680, height: 330)), ("dl-series", AnyView(DetailSheet(detail: .series(model.series[0]))), NSSize(width: 680, height: 620))] {
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false); w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: v.environmentObject(model).environmentObject(player).environmentObject(windows).environmentObject(downloads))
            w.setContentSize(size); w.center(); w.makeKeyAndOrderFront(nil); await wait(3); snap(n, w); w.orderOut(nil)
        }
    }
    /// Like the real provider: accepts one request, then refuses anything sent too soon after it.
    func strict() async {
        _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/limit?n=0&strict=2.5")!)
        model.account = nil; var first: AppModel? = AppModel()
        check(await first!.connect(account, remember: false), "signs in"); check(first!.error != nil, "is refused right after")
        check(await until(20) { first!.liveCategories.count == 2 && !first!.movieCategories.isEmpty }, "slows down and gets some sections")
        first!.account = nil; first = nil; await wait(5)      // the app is closed part-way
        let b = (await stats()["api"] as! [String]).count
        let again = AppModel(); _ = await again.open(account); await again.retry()
        check(await until(40) { again.error == nil && !again.loading && again.series.count == 1 }, "finishes after being reopened")
        let later = (await stats()["api"] as! [String]).dropFirst(b)
        check(!later.contains { $0.contains("login") || $0.contains("live_categories") }, "without repeating what it already had")
        check(again.channels.count == 40 && again.movies.count == 65 && again.liveCategories.count == 2, "everything is there"); print(await stats()["api"] as! [String])
    }
    func limits() async {
        func calls() async -> [String] { (await stats()["api"] as! [String]) }
        func limit(_ n: Int) async { _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/limit?n=\(n)")!) }
        model.account = nil
        check(await !model.open(account), "nothing saved yet"); check(await model.connect(account, remember: false), "signs in")
        let first = await calls(); let times = first.compactMap { Double($0.split(separator: " ")[0]) }
        print("gaps", zip(times, times.dropFirst()).map { String(format: "%.2f", $1 - $0) })
        check(first.count == 7 && times.last! - times[0] > 5.3 && zip(times, times.dropFirst()).allSatisfy { $1 - $0 > 0.4 }, "first launch: 7 requests, spaced out")
        await wait(0.5); await limit(0)
        let next = AppModel(); check(await next.open(account), "second launch uses the saved library")
        check(next.channels.count == 40 && next.movies.count == 65 && next.movieCategories.count == 2, "with everything in it"); check(await calls().isEmpty, "and makes no requests")
        await limit(1); let r = AppModel(); r.account = nil; _ = await r.open(account); await r.reload()
        check(r.error?.contains("limiting") == true && r.channels.count == 40, "when limited, the library stays usable (\(r.error ?? ""))")
        check(await calls().count == 1, "and it stops at once instead of pushing on")
        check(await until(30) { r.error == nil && !r.loading }, "then recovers by itself"); check(await calls().count == 7, "without repeating itself (\(await calls().count) requests)")
        await limit(0); for i in 1...30 { model.wantGuide(i) }; for i in 1...20 { model.dropGuide(i) }; await wait(13)
        let g = await calls().count; check(g <= 11 && g >= 8, "guide only asks for channels still on screen (\(g) of 30)")
        _ = await until(5) { false }; let g2 = await calls().count; for i in 21...30 { model.wantGuide(i) }; await wait(1.5); check(await calls().count == g2, "and doesn't ask twice")
        // A block page is not a rate limit: say so, and don't keep knocking.
        _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/limit?n=9&page=1")!)
        let b = AppModel(); check(await !b.connect(account, remember: false) && b.error?.contains("blocking") == true, "a block page is named as one (\(b.error ?? ""))")
        await wait(6); check(await calls().count == 1, "and isn't retried")
        let page = (try? String(contentsOf: XtreamClient.refusalFile, encoding: .utf8)) ?? ""
        check(page.contains("Blocked") && page.contains("(login)") && !page.contains("p+s") && !page.contains("p%2Bs") && !page.contains("&amp;x") && page.components(separatedBy: "(login)").count >= 6 && !page.contains("secretcookie"), "the page is kept without the login")
        await limit(5); for i in 1...10 { model.wantGuide(i) }; await wait(1.5); check(await calls().count == 1, "guide stops when limited")
        let text = (try? FileManager.default.contentsOfDirectory(at: UserData.folder, includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }.joined()) ?? ""
        check(!text.isEmpty && !text.contains("p+s"), "saved library holds no password")
    }
    func cats() async {
        check(await model.connect(account, remember: false), "signs in")
        model.setCategories(.movie, order: ["2", "1"], hidden: ["1"])
        check(model.categories(.movie).map(\.name) == ["Drama"] && model.categories(.movie, includeHidden: true).map(\.name) == ["Drama", "Action"], "hides and reorders")
        check(model.visibleMovies.count == 60 && !model.visibleMovies.contains { $0.categoryID == "1" } && model.movies.count == 65, "hidden movies leave the library")
        check(model.visibleChannels.count == 40 && model.visibleSeries.count == 1, "other sections are untouched")
        model.moveCategoryToTop(.live, "2"); check(model.categories(.live).map(\.id) == ["2", "1"], "move to top")
        model.hideCategory(.live, "1"); check(model.visibleChannels.count == 20, "hide from the right-click menu")
        let again = AppModel(); _ = await again.connect(account, remember: false)
        check(again.categories(.movie).map(\.id) == ["2"] && again.visibleChannels.count == 20, "remembered next time")
        let old = try? JSONDecoder().decode(UserData.self, from: Data(#"{"favorites":["movie:1"],"history":[]}"#.utf8))
        check(old?.favorites == ["movie:1"], "favorites from the earlier version still load")
        model.setCategories(.movie, order: ["1", "2"], hidden: []); check(model.visibleMovies.count == 65, "showing again brings them back")
        for (n, v) in [("cat-list", AnyView(RootView(section: .live))), ("cat-edit", AnyView(CategoryEditor(kind: .movie)))] {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: v.environmentObject(model).environmentObject(player).environmentObject(windows).environmentObject(downloads))
            if n == "cat-list" { w.setContentSize(NSSize(width: 1000, height: 560)) }
            w.center(); w.makeKeyAndOrderFront(nil); await wait(2); snap(n, w); w.orderOut(nil)
        }
    }

    /// Counts white pixels in the lower part of the picture, where subtitles are drawn.
    func white(_ name: String) -> Int {
        let n = "\(name)-\(port)"; snap(n)
        guard let i = NSImage(contentsOfFile: "\(scratch)/\(n).png")?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return -1 }
        let w = 640, h = 360; var px = [UInt8](repeating: 0, count: w * h * 4)
        CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            .draw(i, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (h / 2..<h - 12).reduce(0) { r, y in r + (12..<w - 12).filter { x in (0..<3).allSatisfy { px[(y * w + x) * 4 + $0] > 200 } }.count }
    }
    func subs() async {
        let media = URL(fileURLWithPath: scratch).deletingLastPathComponent().appendingPathComponent("media")
        let a = PlayerController.readableSubtitles(media.appendingPathComponent("arabic.srt")).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        check(a?.contains("مرحبا بكم") == true, "old Arabic text encoding is converted")
        check(PlayerController.readableSubtitles(media.appendingPathComponent("film.mp4")) == nil, "a file that isn't subtitles is refused")
        player.setSubtitleSize(100); player.shareMode = true
        player.play(movie(1, "mp4"), from: 12); check(await until(12) { self.player.state == .playing && self.player.usesApplePlayer }, "plays")
        await wait(1); let none = white("sub-none")
        player.loadSubtitles(media.appendingPathComponent("one.srt"))
        check(await until(12) { self.player.state == .playing && self.player.subtitleTracks.count > 1 && self.player.subtitleTrack != -1 }, "a loaded file is selected")
        check(player.position < 20, "without losing your place"); await wait(1); let some = white("sub-on")
        check(none == 0 && some > 100, "and appears on screen (\(none) then \(some) white pixels)")
        player.setSubtitleSize(200); _ = await until(10) { self.player.state == .playing }; await wait(2); let big = white("sub-big")
        check(Double(big) > Double(some) * 1.8, "XL is bigger (\(big))")
        player.setSubtitleDelay(15); await wait(2); player.seek(to: 14); await wait(2); let late = white("sub-late"); check(late == 0, "later timing moves it (\(late))")
        player.setSubtitleDelay(0); player.seek(to: 14); await wait(2); let back = white("sub-back"); check(back > 100, "and reset brings it back (\(back))")
        player.setFaceTimeMode(true); _ = await until(10) { self.player.state == .playing }; await wait(2.5)
        let kept = white("sub-facetime"); check(kept > 100, "subtitles survive switching FaceTime mode (\(kept))")
        player.setSubtitleSize(100)
        player.play(movie(2, "mkv")); check(player.subtitleFile == nil && player.subtitleDelay == 0, "the next movie starts clean")
    }
    func night() async {
        player.setSubtitleSize(100); player.shareMode = true
        player.play(movie(6, "mp4"), from: 20); check(await until(12) { self.player.state == .playing }, "plays")
        check(await until(4) { self.player.subtitleTracks.count > 1 }, "finds the built-in subtitles")
        check(windows.window?.standardWindowButton(.closeButton)?.isHidden == true, "no window buttons when Share Mode was already on")
        player.selectSubtitle(-1); await wait(1); check(white("night-off") == 0, "subtitles are off")
        let at = player.position; player.whatDidTheySay()
        check(player.isReplaying && player.position < at - 8, "What did they say? goes back 10 seconds")
        await wait(4); let w = white("night-replay"); check(w > 100, "and shows subtitles (\(w))")
        check(await until(12) { !self.player.isReplaying }, "until the part is over"); check(player.position >= at, "at the right moment (\(Int(at))s, \(Int(player.position))s)")
        await wait(1.5); check(player.subtitleTrack == -1 && white("night-after") == 0, "then turns them off again")
        player.startCountdown(); check(player.countdown == 3 && player.isPaused, "the countdown pauses the movie"); await wait(0.5); snap("night-countdown")
        let p = player.position; check(await until(5) { self.player.countdown == nil && !self.player.isPaused }, "then it starts by itself")
        check(await until(3) { self.player.position > p + 0.5 }, "and plays")
        player.startCountdown(); await wait(1.2); player.togglePause(); check(player.countdown == nil && !player.isPaused, "pressing play skips the countdown")
        player.selectSubtitle(player.subtitleTracks.last!.id); player.setFaceTimeMode(true); _ = await until(10) { self.player.state == .playing }
        check(await until(5) { self.player.subtitleTrack != -1 }, "a chosen track survives switching FaceTime mode")
        player.togglePause(); await wait(0.5); let q = player.position; var s = player.sound; s.boost = 0; s.evenVolume = false; s.clearDialogue = false; player.setSound(s); await wait(4)
        check(player.isPaused && abs(player.position - q) < 2, "stays paused when the stream reopens (\(q), \(player.position))")
        player.play(movie(2, "mkv")); _ = await until(10) { self.player.state == .playing }; await wait(12); player.whatDidTheySay()
        check(player.notice != nil && !player.isReplaying, "says so when there are no subtitles")
    }
    func share() async {
        player.play(movie(2, "mkv")); check(await until(12) { self.player.state == .playing }, "plays"); check(windows.overlay.visible, "controls start visible")
        await wait(0.5); snap("controls")
        player.shareMode = true; await wait(1)
        check(!windows.overlay.visible, "Share Mode hides the controls"); check(windows.window?.standardWindowButton(.closeButton)?.isHidden == true, "and the window buttons")
        check(windows.window?.title == "Movie", "window name gives nothing away"); snap("share")
        windows.clicked(); check(windows.overlay.visible, "a click brings controls back"); let m = NSEvent.mouseLocation, box = windows.window!.frame, o = windows.overlay
        print("pointer", Int(m.x - box.minX), Int(m.y - box.minY), "of", Int(box.width), Int(box.height), "hovering", o.hovering, "panel", o.panelOpen, "menu", o.menuOpen, "buttons", NSEvent.pressedMouseButtons)
        if o.hovering { print("  note: the real pointer is resting on the controls, so it is ignored here"); o.hovering = false }
        check(await until(6) { !self.windows.overlay.visible }, "and they hide again")
        windows.resize(width: 1280); await wait(0.6); let f = windows.window!.frame.size
        check(abs(f.width / f.height - 16.0 / 9) < 0.02 && f.width <= 1280, "720p preset keeps the shape (\(Int(f.width))x\(Int(f.height)))")
        windows.onTop = true; check(windows.window?.level == .floating, "stays on top when asked")
        player.shareMode = false; await wait(0.3); check(windows.overlay.visible, "controls return after Share Mode")
        windows.overlay.hovering = true; windows.scheduleHide(); await wait(5); check(windows.overlay.visible, "controls stay while the pointer is on them")
        windows.overlay.hovering = false; windows.overlay.panelOpen = true; await wait(5); check(windows.overlay.visible, "and while the sound panel is open")
        windows.overlay.panelOpen = false; NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil); await wait(5)
        check(windows.overlay.visible, "and while a menu is open"); snap("back")
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        check(await until(6) { !self.windows.overlay.visible }, "then hide when nothing is in use")
        var shown = 0; windows.showLibrary = { shown += 1 }
        let at = player.position; windows.back(); await wait(0.4)
        check(shown > 0 && player.item == nil && windows.window?.isVisible == false, "Back closes the video and shows the library")
        check(abs((model.record(movie(2, "mkv"))?.position ?? 0) - at) < 2, "and keeps your place")
        player.play(movie(2, "mkv")); _ = await until(10) { self.player.state == .playing }
        windows.fullScreen(); await wait(2); let full = windows.window!.styleMask.contains(.fullScreen); shown = 0; windows.back(); await wait(2.5)
        check(full && shown > 0 && windows.window?.isVisible == false && !windows.window!.styleMask.contains(.fullScreen), "Back works from full screen (was full: \(full))")
    }

    /// Records exactly what the player outputs, so loudness can be measured.
    func capture(_ name: String) async {
        player.engineOptions = ["--aout=afile", "--audiofile-file=\(scratch)/\(name).wav"]; player.muted = false; player.volume = 1
        let sets: [String: SoundSettings] = ["plain": SoundSettings(), "boost": SoundSettings(boost: 12), "even": SoundSettings(evenVolume: true),
                                             "boost18": SoundSettings(boost: 18), "facetime": SoundSettings(boost: 6, evenVolume: true, clearDialogue: true), "change": SoundSettings(boost: 1), "max": SoundSettings(boost: 18, evenVolume: true, clearDialogue: true)]
        player.setSound(sets[name]!)
        player.play(movie(2, "mkv")); check(await until(12) { self.player.state == .playing }, "plays")
        if name == "change" { await wait(5); player.setSound(sets["facetime"]!); await wait(12) } else { await wait(17) }
    }
}
