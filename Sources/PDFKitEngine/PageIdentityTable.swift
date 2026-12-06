import PDFKit
import ReaderCore

public enum PDFPageEditError: LocalizedError {
    case invalidIdentityTable, unknownPage, invalidIndex(Int), invalidRotation, invalidOrder, copyFailed
    case annotationMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .invalidIdentityTable: "The page identifiers do not match the PDF's pages."
        case .unknownPage: "The selected page is no longer in this PDF."
        case .invalidIndex(let index): "Page index \(index) is outside the document."
        case .invalidRotation: "Rotate a page by 90 degrees clockwise or counterclockwise."
        case .invalidOrder: "The page order must contain each existing page exactly once."
        case .copyFailed: "PDFKit could not copy the selected PDF page."
        case .annotationMismatch(let reason): reason
        }
    }
}

/// Owned by the same executor as its PDFDocument. PDFPage wrappers are cached weakly
/// so assigning IDs does not force the document to keep every page decoded.
public final class PageIdentityTable {
    public let document: PDFDocument
    public private(set) var pageIDs: [PageID]
    private var positions: [PageID: Int]
    private final class Entry {
        let id: PageID
        init(_ id: PageID) { self.id = id }
    }
    private let observed = NSMapTable<PDFPage, Entry>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )
    private var touchedPages: Set<PageID> = []
    private var pageOrderMutated = false

    public convenience init(document: PDFDocument) {
        self.init(document, ids: (0..<document.pageCount).map { _ in PageID() })
    }

    public convenience init(document: PDFDocument, pageIDs: [PageID]) throws {
        guard pageIDs.count == document.pageCount, Set(pageIDs).count == pageIDs.count else {
            throw PDFPageEditError.invalidIdentityTable
        }
        self.init(document, ids: pageIDs)
    }

    private init(_ document: PDFDocument, ids: [PageID]) {
        self.document = document
        pageIDs = ids
        positions = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
    }

    public func id(at index: Int) -> PageID? {
        pageIDs.indices.contains(index) ? pageIDs[index] : nil
    }

    public func index(of id: PageID) -> Int? { positions[id] }

    public func id(for page: PDFPage) -> PageID? {
        guard page.document === document else { return nil }
        if let entry = observed.object(forKey: page), positions[entry.id] != nil { return entry.id }
        guard let id = id(at: document.index(for: page)) else { return nil }
        observed.setObject(Entry(id), forKey: page)
        return id
    }

    public func page(for id: PageID) -> PDFPage? {
        guard let index = positions[id], let page = document.page(at: index) else { return nil }
        observed.setObject(Entry(id), forKey: page)
        touchedPages.insert(id)
        return page
    }

    /// Fast O(1) CoreGraphics check that skips instantiating untouched annotation-free PDFPages.
    public func mayHaveAnnotations(for id: PageID) -> Bool {
        if pageOrderMutated || touchedPages.contains(id) { return true }
        guard let index = positions[id] else { return true }
        return CGPDFInspection.hasAnnotations(in: document, at: index)
    }

    func inserted(_ id: PageID, at index: Int) {
        pageIDs.insert(id, at: index)
        touchedPages.insert(id)
        pageOrderMutated = true
        updatePositions(from: index)
    }

    func removed(_ page: PDFPage, at index: Int) {
        observed.removeObject(forKey: page)
        let id = pageIDs.remove(at: index)
        positions.removeValue(forKey: id)
        touchedPages.remove(id)
        pageOrderMutated = true
        updatePositions(from: index)
    }

    func moved(from old: Int, to index: Int) {
        pageIDs.insert(pageIDs.remove(at: old), at: index)
        pageOrderMutated = true
        for position in min(old, index)...max(old, index) {
            positions[pageIDs[position]] = position
        }
    }

    private func updatePositions(from index: Int) {
        for position in index..<pageIDs.count { positions[pageIDs[position]] = position }
    }
}
