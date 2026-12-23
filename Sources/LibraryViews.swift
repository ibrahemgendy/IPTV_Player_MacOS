import SwiftUI

// MARK: images

@MainActor final class ImageStore {
    static let shared = ImageStore()
    private let cache = NSCache<NSString, NSImage>()
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = URLCache(memoryCapacity: 20_000_000, diskCapacity: 300_000_000)
        c.requestCachePolicy = .returnCacheDataElseLoad
        c.timeoutIntervalForRequest = 15
        c.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: c)
    }()
    init() { cache.countLimit = 600 }
    func cached(_ s: String) -> NSImage? { cache.object(forKey: s as NSString) }
    func load(_ s: String) async -> NSImage? {
        if let i = cached(s) { return i }
        guard let url = URL(string: s), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let (d, _) = try? await session.data(from: url) else { return nil }
        let cg = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 480] as CFDictionary)
        }.value
        guard let cg else { return nil }
        let i = NSImage(cgImage: cg, size: .zero)
        cache.setObject(i, forKey: s as NSString)
        return i
    }
}

struct RemoteImage: View {
    let address: String?; let symbol: String; var fit = false
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill) }
            else { Rectangle().fill(.quaternary); Image(systemName: symbol).font(.title2).foregroundStyle(.secondary) }
        }
        .task(id: address) {
            image = address.flatMap { ImageStore.shared.cached($0) }
            guard image == nil, let address else { return }
            try? await Task.sleep(for: .milliseconds(200))     // skip pictures that are only scrolled past
            if !Task.isCancelled { image = await ImageStore.shared.load(address) }
        }
        .accessibilityHidden(true)
    }
}

// MARK: pieces

struct FavoriteButton: View {
    @EnvironmentObject var model: AppModel
    let key: String
    var body: some View {
        let on = model.isFavorite(key)
        Button { model.toggleFavorite(key) } label: { Image(systemName: on ? "star.fill" : "star").foregroundStyle(on ? .yellow : .secondary) }
            .buttonStyle(.borderless).help(on ? "Remove from Favorites" : "Add to Favorites")
            .accessibilityLabel(on ? "Remove from Favorites" : "Add to Favorites")
    }
}

struct PosterCard: View {
    let title: String; let image: String?; var symbol = "film"; var subtitle: String?; var progress: Double?
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Color.clear.aspectRatio(2 / 3, contentMode: .fit)
                    .overlay { RemoteImage(address: image, symbol: symbol) }
                    .overlay(alignment: .bottom) { if let progress { ProgressView(value: progress).padding(6) } }
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                Text(title).font(.callout.weight(.medium)).lineLimit(2, reservesSpace: subtitle == nil).multilineTextAlignment(.leading)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct ChannelRow: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: PlayerController
    let channel: Channel; let queue: () -> [Channel]
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { t in
            let (now, next) = model.nowNext(channel.id, at: t.date)
            HStack(spacing: 12) {
                RemoteImage(address: channel.icon, symbol: "tv", fit: true).frame(width: 52, height: 36).clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(channel.name).fontWeight(.medium).lineLimit(1)
                    if let now {
                        Text(now.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView(value: min(1, max(0, t.date.timeIntervalSince(now.start) / max(1, now.end.timeIntervalSince(now.start)))))
                            .controlSize(.mini).frame(maxWidth: 200)
                    }
                }
                Spacer()
                if let next {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Next, \(next.start.formatted(date: .omitted, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                        Text(next.title).font(.caption).lineLimit(1)
                    }.frame(maxWidth: 220, alignment: .trailing)
                }
                if player.item?.id == "live:\(channel.id)" { Image(systemName: "play.circle.fill").foregroundStyle(.tint).accessibilityLabel("Playing") }
                FavoriteButton(key: channel.key)
            }
        }
        .padding(.vertical, 3).contentShape(Rectangle())
        .onTapGesture { player.play(PlayItem(channel), queue: queue().map(PlayItem.init)) }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { player.play(PlayItem(channel), queue: queue().map(PlayItem.init)) }
        .task {
            // Channels scrolled past quickly are never asked for.
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { model.wantGuide(channel.id) }
        }
        .onDisappear { model.dropGuide(channel.id) }
    }
}

struct CategoryList: View {
    @EnvironmentObject var model: AppModel
    let kind: LibraryKind; @Binding var selection: String
    @State private var editing = false
    var body: some View {
        let shown = model.categories(kind)
        let all = kind == .live ? model.liveCategories : kind == .movie ? model.movieCategories : model.seriesCategories
        VStack(spacing: 0) {
            List(selection: Binding(get: { selection }, set: { selection = $0 ?? "" })) {
                Text("All").tag("")
                ForEach(shown) { c in
                    Text(c.name).lineLimit(1).tag(c.id).contextMenu {
                        Button("Move to Top") { model.moveCategoryToTop(kind, c.id) }
                        Button("Hide") { model.hideCategory(kind, c.id) }
                    }
                }
            }
            Divider()
            Button { editing = true } label: {
                Label(shown.count < all.count ? "Edit Categories (\(all.count - shown.count) hidden)" : "Edit Categories", systemImage: "slider.horizontal.3")
                    .font(.callout).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).padding(10).disabled(all.isEmpty)
        }
        .frame(minWidth: 180, idealWidth: 210, maxWidth: 300)
        .sheet(isPresented: $editing) { CategoryEditor(kind: kind).environmentObject(model) }
        .onChange(of: shown.map(\.id)) { _, ids in if !ids.contains(selection) { selection = "" } }
    }
}

struct CategoryEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let kind: LibraryKind
    @State private var list: [Category] = []
    @State private var hidden: Set<String> = []
    @State private var filter = ""

    private var matches: [Category] {
        filter.isEmpty ? list : list.filter { $0.name.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Categories").font(.title2.bold())
            Text("Untick a category to hide it everywhere, including search. Drag to change the order.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Find a category", text: $filter).textFieldStyle(.roundedBorder)
                Button(filter.isEmpty ? "Show All" : "Show These") { hidden.subtract(matches.map(\.id)) }
                Button(filter.isEmpty ? "Hide All" : "Hide These") { hidden.formUnion(matches.map(\.id)) }
            }
            List {
                ForEach(matches) { c in
                    HStack {
                        Toggle(c.name, isOn: Binding(get: { !hidden.contains(c.id) }, set: { if $0 { hidden.remove(c.id) } else { hidden.insert(c.id) } }))
                            .toggleStyle(.checkbox).lineLimit(1)
                        Spacer()
                        if filter.isEmpty { Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true) }
                    }
                }.onMove(perform: filter.isEmpty ? { list.move(fromOffsets: $0, toOffset: $1) } : nil)
            }.frame(height: 340)
            HStack {
                Text("\(list.count - hidden.count) of \(list.count) shown").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { model.setCategories(kind, order: list.map(\.id), hidden: hidden); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480)
        .onAppear {
            list = model.categories(kind, includeHidden: true)
            hidden = Set(list.map(\.id).filter { model.isHidden(kind, $0) })
        }
    }
}

let posterColumns = [GridItem(.adaptive(minimum: 130, maximum: 180), spacing: 16, alignment: .top)]

// MARK: sections

struct LiveView: View {
    @EnvironmentObject var model: AppModel
    @State private var category = ""
    var body: some View {
        let list = category.isEmpty ? model.visibleChannels : model.visibleChannels.filter { $0.categoryID == category }
        HSplitView {
            CategoryList(kind: .live, selection: $category)
            if list.isEmpty { EmptyNote("No channels here", "tv", loading: model.loading) }
            else { List(list) { c in ChannelRow(channel: c) { list } }.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity) }
        }
    }
}

struct MoviesView: View {
    @EnvironmentObject var model: AppModel
    @Binding var sheet: Detail?
    @State private var category = ""
    var body: some View {
        let list = category.isEmpty ? model.visibleMovies : model.visibleMovies.filter { $0.categoryID == category }
        HSplitView {
            CategoryList(kind: .movie, selection: $category)
            if list.isEmpty { EmptyNote("No movies here", "film", loading: model.loading) }
            else {
                ScrollView { LazyVGrid(columns: posterColumns, spacing: 18) {
                    ForEach(list) { m in PosterCard(title: m.name, image: m.icon) { sheet = .movie(m) } }
                }.padding(18) }.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity).id(category)
            }
        }
    }
}

struct SeriesListView: View {
    @EnvironmentObject var model: AppModel
    @Binding var sheet: Detail?
    @State private var category = ""
    var body: some View {
        let list = category.isEmpty ? model.visibleSeries : model.visibleSeries.filter { $0.categoryID == category }
        HSplitView {
            CategoryList(kind: .series, selection: $category)
            if list.isEmpty { EmptyNote("No series here", "rectangle.stack", loading: model.loading) }
            else {
                ScrollView { LazyVGrid(columns: posterColumns, spacing: 18) {
                    ForEach(list) { s in PosterCard(title: s.name, image: s.icon, symbol: "rectangle.stack") { sheet = .series(s) } }
                }.padding(18) }.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity).id(category)
            }
        }
    }
}

struct EmptyNote: View {
    let text: String, symbol: String, loading: Bool
    init(_ t: String, _ s: String, loading: Bool = false) { text = t; symbol = s; self.loading = loading }
    var body: some View {
        Group {
            if loading { ProgressView("Loading your library…") }
            else { ContentUnavailableView(text, systemImage: symbol) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: PlayerController
    var body: some View {
        let resume = Array(model.continueWatching.prefix(20))
        let recent = Array(model.data.history.prefix(20))
        if recent.isEmpty {
            if model.loading { EmptyNote("", "", loading: true) }
            else {
                ContentUnavailableView("Ready to watch", systemImage: "play.tv", description:
                    Text("\(model.visibleChannels.count) channels, \(model.visibleMovies.count) movies and \(model.visibleSeries.count) series are in the sidebar."))
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if !resume.isEmpty { row("Continue Watching", resume, progress: true) }
                    row("Recently Watched", recent, progress: false)
                }.padding(20)
            }
        }
    }
    private func row(_ title: String, _ list: [WatchRecord], progress: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title2.bold())
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(list) { r in
                        PosterCard(title: r.item.title, image: r.item.image, symbol: r.item.kind == .live ? "tv" : "film",
                                   subtitle: r.item.subtitle ?? (r.item.kind == .live ? "Live TV" : nil),
                                   progress: progress ? r.progress : nil) { Task { await start(r) } }
                            .frame(width: 140)
                            .contextMenu { Button("Remove from History") { model.forget(r.id) } }
                    }
                }.padding(.bottom, 10)
            }
        }
    }
    private func start(_ r: WatchRecord) async {
        // Start at once; fill in the episode list afterwards so Next still works.
        var queue: [PlayItem] = []
        if r.item.kind == .live { queue = model.visibleChannels.map(PlayItem.init) }
        player.play(r.item, queue: queue)
        if let sid = r.item.seriesID, let s = model.series.first(where: { $0.id == sid }),
           let (_, eps) = try? await model.client?.seriesInfo(sid) {
            player.setQueue(eps.map { PlayItem($0, of: s) }, ifPlaying: r.item.id)
        }
    }
}

struct FavoritesView: View {
    @EnvironmentObject var model: AppModel
    @Binding var sheet: Detail?
    var body: some View {
        ResultsView(channels: model.channels.filter { model.isFavorite($0.key) }, movies: model.movies.filter { model.isFavorite($0.key) },
                    series: model.series.filter { model.isFavorite($0.key) }, empty: "Star something to see it here", sheet: $sheet)
    }
}

struct SearchView: View {
    @EnvironmentObject var model: AppModel
    let query: String
    @Binding var sheet: Detail?
    @State private var found: ([Channel], [Movie], [Series]) = ([], [], [])
    var body: some View {
        ResultsView(channels: found.0, movies: found.1, series: found.2, empty: "Nothing found", sheet: $sheet)
            .task(id: query) {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                let words = query.split(separator: " ").map(String.init), (c, m, s) = (model.visibleChannels, model.visibleMovies, model.visibleSeries)
                let r = await Task.detached(priority: .userInitiated) {
                    func hit(_ n: String) -> Bool { words.allSatisfy { n.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil } }
                    return (Array(c.lazy.filter { hit($0.name) }.prefix(100)), Array(m.lazy.filter { hit($0.name) }.prefix(200)),
                            Array(s.lazy.filter { hit($0.name) }.prefix(200)))
                }.value
                if !Task.isCancelled { found = r }
            }
    }
}

struct ResultsView: View {
    let channels: [Channel], movies: [Movie], series: [Series], empty: String
    @Binding var sheet: Detail?
    var body: some View {
        if channels.isEmpty && movies.isEmpty && series.isEmpty { EmptyNote(empty, "magnifyingglass") }
        else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !channels.isEmpty {
                        Text("Live TV").font(.title2.bold())
                        ForEach(channels) { c in ChannelRow(channel: c) { channels } }
                    }
                    if !movies.isEmpty {
                        Text("Movies").font(.title2.bold())
                        LazyVGrid(columns: posterColumns, spacing: 18) { ForEach(movies) { m in PosterCard(title: m.name, image: m.icon) { sheet = .movie(m) } } }
                    }
                    if !series.isEmpty {
                        Text("Series").font(.title2.bold())
                        LazyVGrid(columns: posterColumns, spacing: 18) { ForEach(series) { s in PosterCard(title: s.name, image: s.icon, symbol: "rectangle.stack") { sheet = .series(s) } } }
                    }
                }.padding(20)
            }
        }
    }
}

// MARK: details

enum Detail: Identifiable {
    case movie(Movie), series(Series)
    var id: String { switch self { case .movie(let m): return m.key; case .series(let s): return s.key } }
}

struct DetailSheet: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss
    let detail: Detail
    @State private var info = TitleInfo()
    @State private var episodes: [Episode] = []
    @State private var season = 1
    @State private var loading = true
    @State private var error: String?

    private var name: String { switch detail { case .movie(let m): return m.name; case .series(let s): return s.name } }
    private var icon: String? { switch detail { case .movie(let m): return m.icon; case .series(let s): return s.icon } }
    private var rating: Double? { switch detail { case .movie(let m): return m.rating; case .series(let s): return s.rating } }
    private var plot: String? { if let p = info.plot { return p }; if case .series(let s) = detail { return s.plot }; return nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 20) {
                RemoteImage(address: icon, symbol: "film").frame(width: 150, height: 225).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) { Text(name).font(.title.bold()).textSelection(.enabled); Spacer(); FavoriteButton(key: detail.id).font(.title2) }
                    let facts = [info.released, info.duration, info.genre, rating.flatMap { $0 > 0 ? "★ \($0.formatted(.number.precision(.fractionLength(0...1))))" : nil }].compactMap { $0 }
                    if !facts.isEmpty { Text(facts.joined(separator: "  ·  ")).font(.callout).foregroundStyle(.secondary) }
                    if case .movie(let m) = detail { movieButtons(PlayItem(m)) }
                    if let plot { ScrollView { Text(plot).frame(maxWidth: .infinity, alignment: .leading) }.frame(minHeight: 56, maxHeight: 110) }
                    if let c = info.cast { Text("Cast: \(c)").font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    if let d = info.director { Text("Director: \(d)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                }
            }.padding(20)
            if case .series(let s) = detail { Divider(); episodeList(s) }
            Divider()
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }.padding(12)
        }
        .frame(width: 680).task { await load() }
    }

    @ViewBuilder private func movieButtons(_ item: PlayItem) -> some View {
        let at = model.resumePoint(item)
        HStack {
            Button { begin(item, from: at) } label: { Label(at > 0 ? "Resume at \(clockText(at))" : "Play", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            if at > 0 { Button("Start Over") { begin(item, from: 0) } }
            DownloadButton(item: item, labelled: true)
        }.controlSize(.large).padding(.vertical, 4)
    }

    private func episodeList(_ s: Series) -> some View {
        let seasons = Array(Set(episodes.map(\.season))).sorted()
        return VStack(alignment: .leading, spacing: 0) {
            if !episodes.isEmpty {
                HStack {
                    if seasons.count > 1 {
                        Picker("Season", selection: $season) { ForEach(seasons, id: \.self) { Text("Season \($0)").tag($0) } }.frame(width: 220)
                    }
                    Spacer()
                    let wanted = episodes.filter { $0.season == season }.map { PlayItem($0, of: s) }.filter { downloads.find($0.id) == nil }
                    Button { downloads.add(wanted) } label: { Label("Download Season", systemImage: "arrow.down.circle") }.disabled(wanted.isEmpty)
                }.padding(12)
            }
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if episodes.isEmpty { EmptyNote("No episodes found", "rectangle.stack") }
            else {
                List(episodes.filter { $0.season == season }) { e in
                    let item = PlayItem(e, of: s), rec = model.record(item)
                    HStack {
                    Button { begin(item, from: nil, queue: episodes.map { PlayItem($0, of: s) }) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: (rec?.progress ?? 0) >= 0.95 ? "checkmark.circle.fill" : "play.circle").font(.title2).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(e.number). \(e.title)").lineLimit(1)
                                if let p = e.plot { Text(p).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                if let rec, rec.canResume { ProgressView(value: rec.progress).controlSize(.mini).frame(width: 160) }
                            }
                            Spacer()
                            if let d = e.duration { Text(d).font(.caption).foregroundStyle(.secondary) }
                        }.padding(.vertical, 4).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    DownloadButton(item: item).buttonStyle(.borderless)
                    }
                }
            }
        }.frame(height: 300)
    }

    private func begin(_ item: PlayItem, from: Double?, queue: [PlayItem] = []) { dismiss(); player.play(item, queue: queue, from: from) }

    private func load() async {
        defer { loading = false }
        guard let c = model.client else { return }
        do {
            switch detail {
            case .movie(let m): info = try await c.movieInfo(m.id)
            case .series(let s):
                (info, episodes) = try await c.seriesInfo(s.id)
                let last = model.data.history.first { $0.item.seriesID == s.id }?.item.streamID
                season = episodes.first { $0.id == last }?.season ?? episodes.first?.season ?? 1
            }
        } catch is CancellationError {} catch { self.error = "Details couldn't be loaded. \(error.localizedDescription)" }
    }
}
