import SwiftUI

struct RootView: View {
    enum Section: String, CaseIterable, Identifiable {
        case home = "Home", live = "Live TV", movies = "Movies", series = "Series", favorites = "Favorites", downloads = "Downloads"
        var id: Self { self }
        var symbol: String { switch self { case .home: "house"; case .live: "tv"; case .movies: "film"; case .series: "rectangle.stack"; case .favorites: "star"; case .downloads: "arrow.down.circle" } }
    }
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: PlayerController
    @EnvironmentObject var windows: PlayerWindowManager
    @EnvironmentObject var downloads: DownloadManager
    @Environment(\.openWindow) private var openWindow
    @State private var section: Section?
    @State private var query = ""
    @State private var sheet: Detail?
    @State private var confirmSignOut = false

    init(section: Section? = .home) { _section = State(initialValue: section) }

    var body: some View {
        Group { if model.account == nil { LoginView() } else { library } }
            .onAppear {
                windows.showLibrary = {
                    openWindow(id: "library")   // brings it forward, reopening it if it was closed or minimized
                    NSApp.activate()
                }
            }
    }

    private var library: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $section) { Label($0.rawValue, systemImage: $0.symbol).badge($0 == .downloads ? downloads.unfinished : 0) }
                .navigationSplitViewColumnWidth(min: 150, ideal: 180)
        } detail: {
            VStack(spacing: 0) {
                if let e = model.error {
                    HStack { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow); Text(e).lineLimit(3); Spacer()
                        Button("Try Again") { Task { await model.retry() } }; Button("Dismiss") { model.error = nil } }
                    .padding(10).background(.quaternary)
                }
                Group {
                    if !query.trimmingCharacters(in: .whitespaces).isEmpty { SearchView(query: query, sheet: $sheet) }
                    else {
                        switch section ?? .home {
                        case .home: HomeView()
                        case .live: LiveView()
                        case .movies: MoviesView(sheet: $sheet)
                        case .series: SeriesListView(sheet: $sheet)
                        case .favorites: FavoritesView(sheet: $sheet)
                        case .downloads: DownloadsView()
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if player.isActive {
                    Divider()
                    if player.shareMode {
                        Text("Share only the window named “Movie” on your call. These controls stay private.")
                            .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
                    }
                    TransportBar(player: player, manager: windows, inVideoWindow: false).padding(12)
                }
            }
            .navigationTitle(query.isEmpty ? (section ?? .home).rawValue : "Search")
        }
        .searchable(text: $query, prompt: "Channels, movies, series")
        .toolbar {
            Button { Task { await model.reload() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }.disabled(model.loading)
            Menu {
                if let d = model.info.expires { Text("Expires \(d.formatted(date: .abbreviated, time: .omitted))") }
                if let n = model.info.maxConnections { Text("Streams allowed at once: \(n)") }
                Button("Sign Out…") { confirmSignOut = true }
            } label: { Label("Account", systemImage: "person.crop.circle") }
        }
        .sheet(item: $sheet) { DetailSheet(detail: $0) }
        .confirmationDialog("Sign out of this server?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) { player.stop(); model.signOut() }
        } message: { Text("Your saved login is removed from this Mac. Favorites and history are kept for next time.") }
    }
}

struct LoginView: View {
    @EnvironmentObject var model: AppModel
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
            Text("Connect to your server").font(.title.bold())
            Form {
                TextField("Server URL", text: $server, prompt: Text(verbatim: "http://example.com:8080"))
                TextField("Username", text: $username)
                SecureField("Password", text: $password)
            }.textFieldStyle(.roundedBorder).frame(width: 400).onSubmit(connect)
            if let p = problem ?? model.error { Text(p).foregroundStyle(.red).multilineTextAlignment(.center).frame(maxWidth: 420) }
            Button(action: connect) { if model.loading { ProgressView().controlSize(.small) } else { Text("Connect").frame(width: 90) } }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction).disabled(model.loading)
            Text("Your login is saved in the macOS Keychain and is only sent to your server.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func connect() {
        problem = nil
        guard let a = Account.make(server: server, username: username, password: password) else {
            problem = "Enter the server URL, username and password."; return
        }
        Task { await model.connect(a, remember: true) }
    }
}
