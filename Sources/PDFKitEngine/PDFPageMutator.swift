import PDFKit
import ReaderCore

public struct PDFPageMutator {
    public let identities: PageIdentityTable
    private var document: PDFDocument { identities.document }

    public init(identities: PageIdentityTable) { self.identities = identities }

    public func rotate(_ id: PageID, by degrees: Int) throws {
        guard degrees == 90 || degrees == -90 else { throw PDFPageEditError.invalidRotation }
        guard let page = identities.page(for: id) else { throw PDFPageEditError.unknownPage }
        page.rotation = (page.rotation % 360 + degrees + 360) % 360
    }

    @discardableResult
    public func delete(_ id: PageID) throws -> PDFPage {
        guard let index = identities.index(of: id), let page = document.page(at: index) else {
            throw PDFPageEditError.unknownPage
        }
        document.removePage(at: index)
        identities.removed(page, at: index)
        return page
    }

    /// The destination index is the page's position in the resulting document.
    public func move(_ id: PageID, to index: Int) throws {
        guard let old = identities.index(of: id) else { throw PDFPageEditError.unknownPage }
        guard identities.pageIDs.indices.contains(index) else { throw PDFPageEditError.invalidIndex(index) }
        var order = identities.pageIDs
        order.insert(order.remove(at: old), at: index)
        try reorder(order)
    }

    public func reorder(_ order: [PageID]) throws {
        guard order.count == document.pageCount, Set(order) == Set(identities.pageIDs) else {
            throw PDFPageEditError.invalidOrder
        }
        // Resolve lazy GoTo destinations while their original page indices are still valid.
        // Keeping the actual pages alive preserves Fit and other native destination modes.
        let targets = identities.pageIDs.enumerated().flatMap { index, id -> [PDFPage] in
            guard identities.mayHaveAnnotations(for: id) else { return [] }
            return document.page(at: index)?.annotations.compactMap {
                guard $0.type == "Link" else { return nil }
                return (($0.action as? PDFActionGoTo)?.destination ?? $0.destination)?.page
            } ?? []
        }
        defer { withExtendedLifetime(targets) {} }
        for (index, id) in order.enumerated() {
            guard let old = identities.index(of: id) else { throw PDFPageEditError.unknownPage }
            if old != index {
                // exchangePage can raise an Objective-C exception after mixing inserted
                // and file-backed pages. Retain and move the same PDFPage and its destinations.
                guard let moving = document.page(at: old) else { throw PDFPageEditError.unknownPage }
                document.removePage(at: old)
                document.insert(moving, at: index)
                identities.moved(from: old, to: index)
            }
        }
    }

    /// Copies all source pages before changing the target, including when both documents are the same.
    @discardableResult
    public func insertPages(from source: PDFDocument, indices: [Int], at index: Int) throws -> [PageID] {
        guard (0...document.pageCount).contains(index) else { throw PDFPageEditError.invalidIndex(index) }
        let sourceTable = source === document ? identities : PageIdentityTable(document: source)
        let sourceIDs = try indices.map { index in
            guard let id = sourceTable.id(at: index) else { throw PDFPageEditError.invalidIndex(index) }
            return id
        }
        let links = try CopiedPageLinks(sourceIDs, from: sourceTable)
        let pages = try indices.map { sourceIndex in
            guard sourceIndex >= 0, sourceIndex < source.pageCount, let page = source.page(at: sourceIndex) else {
                throw PDFPageEditError.invalidIndex(sourceIndex)
            }
            return try Self.copy(page)
        }
        let inserted = pages.enumerated().map { offset, page in
            let id = PageID()
            document.insert(page, at: index + offset)
            identities.inserted(id, at: index + offset)
            return id
        }
        do {
            let changes = try links.bindings(in: document, startingAt: index)
            for change in changes { change.apply() }
            return inserted
        } catch {
            for id in inserted.reversed() { try delete(id) }
            throw error
        }
    }

    public func insert(_ page: PDFPage, id: PageID, at index: Int) throws {
        guard (0...document.pageCount).contains(index) else { throw PDFPageEditError.invalidIndex(index) }
        guard identities.index(of: id) == nil else { throw PDFPageEditError.invalidIdentityTable }
        document.insert(try Self.copy(page), at: index)
        identities.inserted(id, at: index)
    }

    public func extract(_ ids: [PageID]) throws -> PDFDocument {
        try extraction(ids).document
    }

    /// Produce standalone bytes for extraction and undo. PDFPage.dataRepresentation alone
    /// drops native /NM entries, including ones on unmodeled annotations such as links.
    public func dataForExtraction(_ ids: [PageID]) throws -> Data {
        try extraction(ids).data
    }

    private func extraction(_ ids: [PageID]) throws -> (document: PDFDocument, data: Data) {
        let links = try CopiedPageLinks(ids, from: identities)
        let output = PDFDocument()
        var inventories: [PDFAnnotationInventory] = []
        for id in ids {
            guard let page = identities.page(for: id) else { throw PDFPageEditError.unknownPage }
            inventories.append(PDFAnnotationInventory(page: page))
            output.insert(try Self.copy(page), at: output.pageCount)
        }
        for change in try links.bindings(in: output) { change.apply() }
        guard let first = output.dataRepresentation(), let staged = PDFDocument(data: first),
              staged.pageCount == ids.count else { throw PDFPageEditError.copyFailed }
        for (index, inventory) in inventories.enumerated() {
            guard let page = staged.page(at: index) else { throw PDFPageEditError.copyFailed }
            try inventory.check(on: page, at: index, restoringIDs: true)
        }
        guard let bytes = staged.dataRepresentation() else { throw PDFPageEditError.copyFailed }
        let final = try PDFPopupLinks.repaired(bytes, pages: inventories.indices.filter { inventories[$0].mayHavePopups })
        guard let verified = PDFDocument(data: final),
              verified.pageCount == ids.count else { throw PDFPageEditError.copyFailed }
        for (index, inventory) in inventories.enumerated() {
            guard let page = verified.page(at: index) else { throw PDFPageEditError.copyFailed }
            try inventory.check(on: page, at: index, restoringIDs: false)
        }
        for change in try links.bindings(in: verified) { try change.verify() }
        return (verified, final)
    }

    private static func copy(_ page: PDFPage) throws -> PDFPage {
        PDFAnnotationCodec.restorePersistedProperties(on: page)
        guard let copy = page.copy() as? PDFPage else { throw PDFPageEditError.copyFailed }
        return copy
    }
}
