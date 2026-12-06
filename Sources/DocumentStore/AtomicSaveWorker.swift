import PDFKit
import PDFKitEngine
import ReaderCore

/// A base file and its edit journal. The worker never receives a live PDFKit object.
public struct DocumentSaveSnapshot: Sendable {
    public let sourceURL: URL
    public let revision: DocumentRevision
    public let sourceData: Data
    public let sourcePageIDs: [PageID]
    public let sourceAnnotations: [PageID: [AnnotationRecord]]
    public let edits: [RevisionedEdit]
    public let expectedPageIDs: [PageID]
    public var expectedPageCount: Int { expectedPageIDs.count }
    public let expectedOutline: [OutlineNode]
    public let expectedAnnotations: [PageID: [AnnotationRecord]]
    public let password: String?
    public var hasOutlineChange: Bool { edits.contains { $0.command.changesOutline } }
    public var needsStructuralWrite: Bool { edits.contains { $0.command.needsStructuralWrite } }

    public init(sourceURL: URL, revision: DocumentRevision, sourceData: Data, sourcePageIDs: [PageID],
                sourceAnnotations: [PageID: [AnnotationRecord]], edits: [RevisionedEdit],
                expectedPageIDs: [PageID], expectedOutline: [OutlineNode],
                expectedAnnotations: [PageID: [AnnotationRecord]], password: String? = nil) {
        self.sourceURL = sourceURL
        self.revision = revision
        self.sourceData = sourceData
        self.sourcePageIDs = sourcePageIDs
        self.sourceAnnotations = sourceAnnotations
        self.edits = edits
        self.expectedPageIDs = expectedPageIDs
        self.expectedOutline = expectedOutline
        self.expectedAnnotations = expectedAnnotations
        self.password = password
    }
}

/// Each session uses a serial actor. Staging, reopening, verification and publication
/// run in one non-reentrant operation on the worker's executor.
public actor AtomicSaveWorker {
    public init() {}

    @discardableResult
    public func save(_ snapshot: DocumentSaveSnapshot, to target: URL) throws -> Data {
        try stage(snapshot, directory: target.deletingLastPathComponent(), publishingTo: target)
    }

    public func snapshotData(_ snapshot: DocumentSaveSnapshot) throws -> Data {
        if snapshot.edits.isEmpty { return snapshot.sourceData }
        return try stage(snapshot, directory: FileManager.default.temporaryDirectory, publishingTo: nil)
    }

    private func stage(_ snapshot: DocumentSaveSnapshot, directory: URL, publishingTo target: URL?) throws -> Data {
        try Task.checkCancellation()
        let files = FileManager.default
        let base = ".LitePDF-\(UUID().uuidString)"
        let first = directory.appendingPathComponent("\(base)-A.pdf")
        let final = directory.appendingPathComponent("\(base)-B.pdf")
        defer {
            try? files.removeItem(at: first)
            try? files.removeItem(at: final)
        }
        let proofs = try autoreleasepool {
            guard let document = PDFDocument(data: snapshot.sourceData) else {
                throw DocumentStoreError.unreadable(snapshot.sourceURL)
            }
            if document.isLocked {
                guard let password = snapshot.password, document.unlock(withPassword: password), !document.isLocked else {
                    throw DocumentStoreError.locked
                }
            }
            let table = try PageIdentityTable(document: document, pageIDs: snapshot.sourcePageIDs)
            for (index, id) in snapshot.sourcePageIDs.enumerated() {
                let records = snapshot.sourceAnnotations[id, default: []]
                guard !records.isEmpty || CGPDFInspection.hasAnnotations(in: document, at: index) else { continue }
                guard let page = table.page(for: id) else { throw PDFPageEditError.unknownPage }
                try SaveValidation.bind(records, to: page)
            }
            for edit in snapshot.edits {
                try Task.checkCancellation()
                try EditReplay.apply(edit.command, to: table, annotationIndex: edit.annotationIndex)
            }
            guard table.pageIDs == snapshot.expectedPageIDs else {
                throw DocumentStoreError.verification("The resulting page order does not match the requested order.")
            }
            let checkOrder = snapshot.edits.contains { $0.command.changesPageOrder }
            let touched = touchedPageIDs(in: snapshot.edits)
            let proofs = try (0..<document.pageCount).map { index in
                let id = table.pageIDs[index]
                if !checkOrder && !touched.contains(id) && !table.mayHaveAnnotations(for: id),
                   let metrics = CGPDFInspection.pageMetrics(in: document, at: index),
                   !metrics.hasAnnotations {
                    return PageProof(metrics: metrics)
                }
                guard let page = document.page(at: index) else { throw PDFPageEditError.invalidIndex(index) }
                return PageProof(page, verifyPageOrder: checkOrder)
            }
            // See docs/exploration-report.md, sections B and C. A temporary page forces
            // Quartz to serialize changed outlines, slash-prefixed contents and FreeText /DA.
            if snapshot.needsStructuralWrite {
                let count = document.pageCount
                document.insert(PDFPage(), at: count)
                document.removePage(at: count)
            }
            guard document.write(to: first) else { throw DocumentStoreError.writeFailed }
            return proofs
        }

        let needsSecondStage = try autoreleasepool { () throws -> Bool in
            let reopened = try open(first, pageCount: snapshot.expectedPageCount)
            var mutated = false
            for (index, proof) in proofs.enumerated() {
                try Task.checkCancellation()
                if proof.inventory.isEmpty && !CGPDFInspection.hasAnnotations(in: reopened, at: index) {
                    continue
                }
                guard let page = reopened.page(at: index) else { throw PDFPageEditError.invalidIndex(index) }
                if try proof.inventory.check(on: page, at: index, restoringIDs: true) {
                    mutated = true
                }
            }
            // Fast path: when no structural rewrite occurred and stage 1 preserved every ID and /DA,
            // skip the redundant second full-file write while keeping full reopen verification below.
            guard snapshot.needsStructuralWrite || mutated else { return false }
            guard reopened.write(to: final) else { throw DocumentStoreError.writeFailed }
            return true
        }

        let stagedFile = needsSecondStage ? final : first

        try autoreleasepool {
            let popupPages = proofs.indices.filter { proofs[$0].inventory.mayHavePopups }
            if !popupPages.isEmpty {
                try PDFPopupLinks.repair(in: stagedFile, pages: popupPages)
            }
            let verified = try open(stagedFile, pageCount: snapshot.expectedPageCount)
            let table = try PageIdentityTable(document: verified, pageIDs: snapshot.expectedPageIDs)
            guard SaveValidation.sameOutline(snapshot.expectedOutline, PDFOutlineCodec.read(from: verified, identities: table)) else {
                throw DocumentStoreError.verification("The bookmark tree or its destinations changed.")
            }
            for (index, id) in snapshot.expectedPageIDs.enumerated() {
                try Task.checkCancellation()
                let proof = proofs[index]
                let expected = snapshot.expectedAnnotations[id, default: []]
                if proof.text == nil && proof.inventory.isEmpty && expected.isEmpty,
                   let metrics = CGPDFInspection.pageMetrics(in: verified, at: index),
                   !metrics.hasAnnotations {
                    try proof.verifyMetrics(metrics, at: index)
                    continue
                }
                guard let page = table.page(for: id) else { throw PDFPageEditError.unknownPage }
                try proof.verifyPage(page, at: index)
                try proof.inventory.check(on: page, at: index, restoringIDs: false)
                try SaveValidation.verifyRecords(expected, on: page, id: id, index: index)
            }
            for edit in snapshot.edits {
                switch edit.command {
                case .insertPage(let page), .deletePage(let page):
                    let remaining = page.links.filter { table.index(of: $0.source) != nil }
                    try PDFPageLinkBindings(remaining, source: table.page(for:), target: table.page(for:)).verify()
                default: break
                }
            }
        }

        let data = try Data(contentsOf: stagedFile, options: .mappedIfSafe)
        if let target {
            let handle = try FileHandle(forWritingTo: stagedFile)
            try handle.synchronize()
            try handle.close()
            try Task.checkCancellation()
            if files.fileExists(atPath: target.path) {
                _ = try files.replaceItemAt(target, withItemAt: stagedFile)
            } else {
                try files.moveItem(at: stagedFile, to: target)
            }
        }
        return data
    }

    private func touchedPageIDs(in edits: [RevisionedEdit]) -> Set<PageID> {
        var ids = Set<PageID>()
        for edit in edits {
            switch edit.command {
            case .addAnnotation(let r), .removeAnnotation(let r): ids.insert(r.pageID)
            case .updateAnnotation(_, let r): ids.insert(r.pageID)
            case .rotatePage(let id, _, _): ids.insert(id)
            case .deletePage(let p), .insertPage(let p): ids.insert(p.id)
            case .replaceOutline, .reorderPages: break
            }
        }
        return ids
    }

    private func open(_ file: URL, pageCount: Int) throws -> PDFDocument {
        guard let document = PDFDocument(url: file), !document.isLocked else {
            throw DocumentStoreError.verification("The staged sibling could not be reopened.")
        }
        guard document.pageCount == pageCount else {
            throw DocumentStoreError.verification("Expected \(pageCount) pages, found \(document.pageCount).")
        }
        return document
    }
}
