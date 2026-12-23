import CryptoKit
import Foundation
import Security

/// The login lives only in the macOS Keychain.
enum Keychain {
    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                              kSecAttrService as String: "IPTV Player",
                                              kSecAttrAccount as String: "server-login"]
    static func load() -> Account? {
        var q = base; q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Account.self, from: d)
    }
    @discardableResult static func save(_ a: Account) -> Bool {
        guard let d = try? JSONEncoder().encode(a) else { return false }
        SecItemDelete(base as CFDictionary)
        var q = base; q[kSecValueData as String] = d
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    static func clear() { SecItemDelete(base as CFDictionary) }
}

/// Favorites and watch history. Contains no login details or stream addresses.
struct UserData: Codable {
    var favorites: Set<String> = []
    var history: [WatchRecord] = []
    var hiddenCategories: Set<String> = []          // "live:12"
    var categoryOrder: [String: [String]] = [:]     // kind -> category ids

    init() {}
    /// Every field is optional so files saved by older versions still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favorites = try c.decodeIfPresent(Set<String>.self, forKey: .favorites) ?? []
        history = try c.decodeIfPresent([WatchRecord].self, forKey: .history) ?? []
        hiddenCategories = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenCategories) ?? []
        categoryOrder = try c.decodeIfPresent([String: [String]].self, forKey: .categoryOrder) ?? [:]
    }

    static var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IPTV Player")

    static func file(for a: Account) -> URL {
        let hash = SHA256.hash(data: Data("\(a.server)|\(a.username)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("library-\(hash).json")
    }
    static func load(for a: Account) -> UserData {
        (try? Data(contentsOf: file(for: a))).flatMap { try? JSONDecoder().decode(UserData.self, from: $0) } ?? UserData()
    }
    func save(for a: Account) {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.file(for: a), options: .atomic)
    }
}

/// The last downloaded library, so opening the app doesn't have to ask the server for everything again.
struct LibraryCache: Codable {
    var date = Date.distantPast      // when every section was last complete
    var info = ServerInfo()
    var pace: Double?                // seconds between requests the provider accepts
    var signedIn: Date?              // last successful sign-in
    var loaded: [String]?            // sections already downloaded, when the rest is still missing
    var liveCategories: [Category] = [], movieCategories: [Category] = [], seriesCategories: [Category] = []
    var channels: [Channel] = [], movies: [Movie] = [], series: [Series] = []

    private static func file(for a: Account) -> URL {
        UserData.file(for: a).deletingPathExtension().appendingPathExtension("cache")
    }
    static func load(for a: Account) async -> LibraryCache? {
        let f = file(for: a)
        return await Task.detached { (try? Data(contentsOf: f)).flatMap { try? JSONDecoder().decode(LibraryCache.self, from: $0) } }.value
    }
    private static let writer = DispatchQueue(label: "library-cache", qos: .utility)   // keeps saves in order
    func save(for a: Account) {
        let f = Self.file(for: a)
        Self.writer.async {
            try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(self).write(to: f, options: .atomic)
        }
    }
}
