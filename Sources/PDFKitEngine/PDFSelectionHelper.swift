import Foundation
import PDFKit
import ReaderCore

public struct PageSelectionGeometry: Equatable, Sendable {
    public let pageID: PageID
    public let bounds: CGRect
    public let lineBounds: [CGRect]
    public let quadPoints: [[CGPoint]]
}

public enum PDFSelectionHelper {
    public static func geometry(for selection: PDFSelection, identities: PageIdentityTable) -> [PageSelectionGeometry] {
        var lines: [PageID: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let rect = line.bounds(for: page)
                guard let id = identities.id(for: page), !rect.isEmpty, !rect.isInfinite else { continue }
                lines[id, default: []].append(rect)
            }
        }
        return selection.pages.compactMap { page in
            guard let id = identities.id(for: page), let rects = lines[id] else { return nil }
            let bounds = rects.reduce(CGRect.null) { $0.union($1) }
            return PageSelectionGeometry(
                pageID: id, bounds: bounds, lineBounds: rects,
                quadPoints: PDFAnnotationCodec.localQuadPoints(for: rects, relativeTo: bounds)
            )
        }
    }

    /// Searches an immutable snapshot off the main actor using a compact evictable page-text index
    /// and bounded multi-core workers, resolving PDFSelection geometry only for matched pages.
    public static func search(_ query: String, data: Data, pageIDs: [PageID], password: String? = nil) async throws -> [SearchHit] {
        try await worker.search(query, data: data, pageIDs: pageIDs, password: password)
    }

    public static func clearSearchIndex() {
        SearchTextCache.shared.clear()
    }

    private static let worker = SearchWorker()
}

private struct SearchSnapshotKey: Hashable, Sendable {
    let byteCount: Int
    let sampleHash: UInt64
    let pageIDsHash: Int

    init(data: Data, pageIDs: [PageID]) {
        byteCount = data.count
        var hash: UInt64 = 14695981039346656037
        func mix(_ slice: Data.SubSequence) {
            for byte in slice {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
        }
        let n = data.count
        if n <= 768 {
            mix(data[...])
        } else {
            mix(data.prefix(256))
            let mid = n / 2 - 128
            mix(data[mid..<(mid + 256)])
            mix(data.suffix(256))
        }
        sampleHash = hash
        var hasher = Hasher()
        hasher.combine(pageIDs.count)
        for id in pageIDs { hasher.combine(id) }
        pageIDsHash = hasher.finalize()
    }
}

private final class SearchTextCache: @unchecked Sendable {
    static let shared = SearchTextCache()

    private struct Entry {
        let key: SearchSnapshotKey
        let pages: [String]
        let approxBytes: Int
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let maxEntries = 2
    private let maxTotalBytes = 12 * 1024 * 1024

    private init() {
        _ = MemoryPressureMonitor.shared.addObserver { [weak self] level in
            guard let self else { return }
            switch level {
            case .warning, .critical: self.clear()
            case .normal: break
            }
        }
    }

    func pages(for key: SearchSnapshotKey) -> [String]? {
        lock.withLock {
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let entry = entries.remove(at: idx)
            entries.insert(entry, at: 0)
            return entry.pages
        }
    }

    func store(_ pages: [String], for key: SearchSnapshotKey) {
        let approxBytes = pages.reduce(0) { $0 + $1.utf8.count + 32 }
        guard approxBytes <= maxTotalBytes else { return }
        lock.withLock {
            entries.removeAll { $0.key == key }
            entries.insert(Entry(key: key, pages: pages, approxBytes: approxBytes), at: 0)
            while entries.count > maxEntries || entries.reduce(0, { $0 + $1.approxBytes }) > maxTotalBytes {
                entries.removeLast()
            }
        }
    }

    func clear() {
        lock.withLock { entries.removeAll(keepingCapacity: false) }
    }
}

private actor SearchWorker {
    enum SearchError: LocalizedError {
        case invalidSnapshot
        var errorDescription: String? { "The PDF search snapshot could not be opened with its page identities." }
    }

    func search(_ query: String, data: Data, pageIDs: [PageID], password: String?) async throws -> [SearchHit] {
        try Task.checkCancellation()
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        guard !pageIDs.isEmpty else { throw SearchError.invalidSnapshot }

        let key = SearchSnapshotKey(data: data, pageIDs: pageIDs)
        let pageTexts: [String]
        if let cached = SearchTextCache.shared.pages(for: key) {
            pageTexts = cached
        } else {
            pageTexts = try await Self.extractPageTexts(data: data, pageCount: pageIDs.count, password: password)
            SearchTextCache.shared.store(pageTexts, for: key)
        }
        try Task.checkCancellation()

        // Match in-memory across cached page texts without touching PDFKit.
        let singleWord = words.count == 1 ? words[0] : nil
        let regex: NSRegularExpression?
        if singleWord == nil {
            let pattern = words.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "\\s+")
            regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        } else {
            regex = nil
        }

        var matchedPages: [(pageIndex: Int, ranges: [NSRange])] = []
        matchedPages.reserveCapacity(min(pageTexts.count, 64))
        for (index, text) in pageTexts.enumerated() {
            try Task.checkCancellation()
            guard !text.isEmpty else { continue }
            let body = text as NSString
            let length = body.length
            var ranges: [NSRange] = []
            var cursor = 0
            if let word = singleWord {
                while cursor < length {
                    let found = body.range(of: word, options: [.caseInsensitive], range: NSRange(location: cursor, length: length - cursor))
                    if found.location == NSNotFound || found.length == 0 { break }
                    ranges.append(found)
                    cursor = NSMaxRange(found)
                }
            } else if let regex {
                while cursor < length {
                    let rest = NSRange(location: cursor, length: length - cursor)
                    guard let range = regex.firstMatch(in: text, range: rest)?.range, range.length > 0 else { break }
                    ranges.append(range)
                    cursor = NSMaxRange(range)
                }
            }
            if !ranges.isEmpty {
                matchedPages.append((pageIndex: index, ranges: ranges))
            }
        }
        try Task.checkCancellation()
        guard !matchedPages.isEmpty else { return [] }

        return try await Self.resolveHits(
            matchedPages: matchedPages, pageTexts: pageTexts, pageIDs: pageIDs, data: data, password: password
        )
    }

    private static func openDocument(data: Data, expectedCount: Int, password: String?) throws -> PDFDocument {
        guard let document = PDFDocument(data: data) else { throw SearchError.invalidSnapshot }
        if document.isLocked {
            guard let password, document.unlock(withPassword: password), !document.isLocked else {
                throw SearchError.invalidSnapshot
            }
        }
        guard document.pageCount == expectedCount else { throw SearchError.invalidSnapshot }
        return document
    }

    private static func extractPageTexts(data: Data, pageCount: Int, password: String?) async throws -> [String] {
        // Validate snapshot upfront before fanning out workers.
        if pageCount <= 24 {
            return try autoreleasepool {
                let doc = try openDocument(data: data, expectedCount: pageCount, password: password)
                var texts = [String]()
                texts.reserveCapacity(pageCount)
                for index in 0..<pageCount {
                    try Task.checkCancellation()
                    texts.append(doc.page(at: index)?.string ?? "")
                }
                return texts
            }
        }
        // Quick count & lock check before spawning parallel workers.
        try autoreleasepool {
            _ = try openDocument(data: data, expectedCount: pageCount, password: password)
        }
        let workers = min(max(2, ProcessInfo.processInfo.activeProcessorCount / 2), 4)
        let chunkSize = (pageCount + workers - 1) / workers
        var chunks: [(start: Int, end: Int)] = []
        var offset = 0
        while offset < pageCount {
            let end = min(pageCount, offset + chunkSize)
            chunks.append((offset, end))
            offset = end
        }
        var results = Array(repeating: "", count: pageCount)
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            for chunk in chunks {
                group.addTask {
                    var local = [String]()
                    local.reserveCapacity(chunk.end - chunk.start)
                    var doc: PDFDocument?
                    var count = 0
                    for idx in chunk.start..<chunk.end {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            if doc == nil {
                                doc = try openDocument(data: data, expectedCount: pageCount, password: password)
                            }
                            local.append(doc?.page(at: idx)?.string ?? "")
                        }
                        count += 1
                        if count.isMultiple(of: 40) { doc = nil }
                    }
                    return (chunk.start, local)
                }
            }
            for try await (start, local) in group {
                for (i, text) in local.enumerated() {
                    results[start + i] = text
                }
            }
        }
        return results
    }

    private static func resolveHits(
        matchedPages: [(pageIndex: Int, ranges: [NSRange])],
        pageTexts: [String],
        pageIDs: [PageID],
        data: Data,
        password: String?
    ) async throws -> [SearchHit] {
        let totalPages = pageIDs.count
        if matchedPages.count <= 24 {
            return try resolveSlice(matchedPages, pageTexts: pageTexts, pageIDs: pageIDs,
                                    data: data, expectedCount: totalPages, password: password)
        }
        let resolveWorkers = min(max(2, ProcessInfo.processInfo.activeProcessorCount / 2), 4)
        let chunkSize = (matchedPages.count + resolveWorkers - 1) / resolveWorkers
        var slices: [(order: Int, items: [(pageIndex: Int, ranges: [NSRange])])] = []
        var offset = 0
        var order = 0
        while offset < matchedPages.count {
            let end = min(matchedPages.count, offset + chunkSize)
            slices.append((order, Array(matchedPages[offset..<end])))
            offset = end
            order += 1
        }
        var ordered = Array(repeating: [SearchHit](), count: slices.count)
        try await withThrowingTaskGroup(of: (Int, [SearchHit]).self) { group in
            for slice in slices {
                group.addTask {
                    let hits = try resolveSlice(slice.items, pageTexts: pageTexts, pageIDs: pageIDs,
                                                data: data, expectedCount: totalPages, password: password)
                    return (slice.order, hits)
                }
            }
            for try await (idx, hits) in group {
                ordered[idx] = hits
            }
        }
        return ordered.flatMap { $0 }
    }

    private static func resolveSlice(
        _ slice: [(pageIndex: Int, ranges: [NSRange])],
        pageTexts: [String],
        pageIDs: [PageID],
        data: Data,
        expectedCount: Int,
        password: String?
    ) throws -> [SearchHit] {
        var hits: [SearchHit] = []
        hits.reserveCapacity(slice.count)
        var doc: PDFDocument?
        var processed = 0
        for item in slice {
            try Task.checkCancellation()
            try autoreleasepool {
                if doc == nil {
                    doc = try openDocument(data: data, expectedCount: expectedCount, password: password)
                }
                guard let page = doc?.page(at: item.pageIndex) else { return }
                let id = pageIDs[item.pageIndex]
                let body = pageTexts[item.pageIndex] as NSString
                for range in item.ranges {
                    try Task.checkCancellation()
                    guard let selection = page.selection(for: range), let matchedText = selection.string,
                          selection.numberOfTextRanges(on: page) > 0 else { continue }
                    hits.append(SearchHit(
                        pageID: id, pageIndex: item.pageIndex, snippet: snippet(in: body, around: range),
                        matchBounds: selection.bounds(for: page), matchText: matchedText,
                        matchRange: selection.range(at: 0, on: page)
                    ))
                }
            }
            processed += 1
            if processed.isMultiple(of: 32) { doc = nil }
        }
        return hits
    }

    private static func snippet(in body: NSString, around match: NSRange) -> String {
        let start = max(0, match.location - 22)
        let end = min(body.length, NSMaxRange(match) + 46)
        let context = body.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let text = body.substring(with: context).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start > 0 ? "…" : "") + text + (end < body.length ? "…" : "")
    }
}
