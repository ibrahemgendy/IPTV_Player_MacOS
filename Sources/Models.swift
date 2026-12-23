import Foundation

struct Category: Identifiable, Hashable, Codable { let id: String; let name: String }

enum LibraryKind: String, Identifiable {
    case live, movie, series
    var id: Self { self }
}

struct Channel: Identifiable, Hashable, Codable {
    let id: Int; let name: String; let icon: String?; let categoryID: String
    var key: String { "live:\(id)" }
}

struct Movie: Identifiable, Hashable, Codable {
    let id: Int; let name: String; let icon: String?; let categoryID: String
    let ext: String; let rating: Double?
    var key: String { "movie:\(id)" }
}

struct Series: Identifiable, Hashable, Codable {
    let id: Int; let name: String; let icon: String?; let categoryID: String
    let plot: String?; let rating: Double?
    var key: String { "series:\(id)" }
}

struct Episode: Identifiable, Hashable {
    let id: Int; let season: Int; let number: Int; let title: String
    let ext: String; let plot: String?; let image: String?; let duration: String?
}

struct TitleInfo {
    var plot: String?; var genre: String?; var cast: String?; var director: String?
    var released: String?; var duration: String?; var backdrop: String?
}

struct Programme: Identifiable, Hashable {
    let title: String; let detail: String; let start: Date; let end: Date
    var id: Date { start }
}

/// Anything that can be played. Never contains the login, so it is safe to save to disk.
struct PlayItem: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case live, movie, episode }
    let kind: Kind
    let streamID: Int
    let title: String
    var subtitle: String?
    var image: String?
    var ext: String
    var seriesID: Int?
    var id: String { "\(kind.rawValue):\(streamID)" }

    init(_ c: Channel) {
        kind = .live; streamID = c.id; title = c.name; image = c.icon; ext = "ts"
    }
    init(_ m: Movie) {
        kind = .movie; streamID = m.id; title = m.name; image = m.icon; ext = m.ext
    }
    init(_ e: Episode, of s: Series) {
        kind = .episode; streamID = e.id; title = s.name
        subtitle = "S\(e.season) E\(e.number) · \(e.title)"
        image = s.icon; ext = e.ext; seriesID = s.id
    }
}

struct WatchRecord: Codable, Identifiable {
    var item: PlayItem
    var position: Double
    var duration: Double
    var date: Date
    var id: String { item.id }
    var progress: Double { duration > 0 ? min(1, position / duration) : 0 }
    var canResume: Bool { item.kind != .live && position > 20 && duration > 0 && progress < 0.95 }
}

func clockText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let s = Int(seconds)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}
