import Foundation

struct SavedReadingState: Codable, Equatable {
    let pageIndex: Int
    let displayModeRaw: Int
    let displaysAsBook: Bool
    let fitMode: String // "width", "page", "custom"
    let scaleFactor: Double
    let readingThemeRaw: Int
    let updatedAt: TimeInterval
}

/// Lightweight UserDefaults persistence for recent PDFs and per-document reading position memory.
@MainActor
final class ReadingPreferencesStore {
    static let shared = ReadingPreferencesStore()

    private let defaults: UserDefaults
    private let recentKey = "dev.litepdf.recentFiles.v1"
    private let positionsKey = "dev.litepdf.readingPositions.v1"
    private let maxRecent = 10
    private let maxPositions = 100

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Recent Files

    func recentURLs() -> [URL] {
        let paths = defaults.stringArray(forKey: recentKey) ?? []
        return paths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func recordRecent(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var paths = (defaults.stringArray(forKey: recentKey) ?? []).filter { $0 != path }
        paths.insert(path, at: 0)
        if paths.count > maxRecent { paths = Array(paths.prefix(maxRecent)) }
        defaults.set(paths, forKey: recentKey)
    }

    func clearRecent() {
        defaults.removeObject(forKey: recentKey)
    }

    // MARK: - Reading Position Memory

    func readingState(for url: URL) -> SavedReadingState? {
        let map = loadPositions()
        return map[canonicalPath(url)]
    }

    func saveReadingState(_ state: SavedReadingState, for url: URL) {
        var map = loadPositions()
        map[canonicalPath(url)] = state
        if map.count > maxPositions {
            let sorted = map.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxPositions)
            map = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
        if let encoded = try? JSONEncoder().encode(map) {
            defaults.set(encoded, forKey: positionsKey)
        }
    }

    private func loadPositions() -> [String: SavedReadingState] {
        guard let data = defaults.data(forKey: positionsKey),
              let decoded = try? JSONDecoder().decode([String: SavedReadingState].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
