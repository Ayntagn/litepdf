import AppKit
import Observation
import PDFKit
import PDFKitEngine
import ReaderCore

@MainActor @Observable public final class DocumentSession {
    public let document: PDFDocument
    public let identities: PageIdentityTable
    public let undoManager = UndoManager()
    public private(set) var url: URL
    public private(set) var revision: DocumentRevision = 0
    public private(set) var pageContentRevision: DocumentRevision = 0
    public private(set) var pageTextRevision: DocumentRevision = 0
    public private(set) var pageLayoutRevision: DocumentRevision = 0
    /// Per-page content revision so single-page edits invalidate only touched thumbnails.
    public private(set) var pageRevisions: [PageID: DocumentRevision] = [:]
    public private(set) var lastModifiedPageIDs: Set<PageID> = []
    public private(set) var isSaving = false
    public private(set) var outlineNodes: [OutlineNode]
    public private(set) var annotationsByPage: [PageID: [AnnotationRecord]]
    public private(set) var lastUndoError: String?
    public var isDirty: Bool { stateID != savedStateID }

    // Revisions increase on every change. History states, in contrast, recur on undo/redo.
    private var stateID: UUID
    private var savedStateID: UUID
    @ObservationIgnored private var baseData: Data
    @ObservationIgnored private var baseContentRevision: DocumentRevision = 0
    @ObservationIgnored private var basePageIDs: [PageID]
    @ObservationIgnored private var baseAnnotations: [PageID: [AnnotationRecord]]
    @ObservationIgnored private var journal: [RevisionedEdit] = []
    @ObservationIgnored private var activeSave: Task<Void, Error>?
    @ObservationIgnored public let unlockPassword: String?
    private let worker = AtomicSaveWorker()

    public init(url: URL, password: String? = nil) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let pdf = PDFDocument(data: data) else { throw DocumentStoreError.unreadable(url) }
        if pdf.isLocked {
            guard let password, pdf.unlock(withPassword: password), !pdf.isLocked else {
                throw DocumentStoreError.locked
            }
        }
        let table = PageIdentityTable(document: pdf)
        var annotations: [PageID: [AnnotationRecord]] = [:]
        for (index, id) in table.pageIDs.enumerated() {
            guard CGPDFInspection.hasAnnotations(in: pdf, at: index) else { continue }
            guard let page = table.page(for: id) else { throw PDFPageEditError.unknownPage }
            let records = PDFAnnotationCodec.read(from: page, pageID: id)
            if !records.isEmpty { annotations[id] = records }
        }
        document = pdf
        identities = table
        self.url = url
        self.unlockPassword = password
        baseData = data
        basePageIDs = table.pageIDs
        baseAnnotations = annotations
        annotationsByPage = annotations
        outlineNodes = PDFOutlineCodec.read(from: pdf, identities: table)
        let initial = UUID()
        stateID = initial
        savedStateID = initial
        undoManager.groupsByEvent = false
    }

    public func apply(_ command: EditCommand) throws {
        if case let .deletePage(snapshot) = command {
            guard let current = identities.page(for: snapshot.id), let archive = PDFDocument(data: snapshot.data),
                  archive.pageCount == 1, let restored = archive.page(at: 0) else {
                throw DocumentStoreError.invalidEdit("The deleted page requires a readable one-page undo snapshot.")
            }
            let proof = PageProof(current, verifyPageOrder: true)
            try proof.verifyPage(restored, at: snapshot.index)
            try proof.inventory.check(on: restored, at: snapshot.index, restoringIDs: false)
            try SaveValidation.verifyRecords(snapshot.annotations, on: restored, id: snapshot.id, index: snapshot.index)
        }
        try perform(command, restoring: UUID(), actionName: command.actionName)
    }

    public func deletePage(_ id: PageID) throws {
        guard let index = identities.index(of: id) else {
            throw PDFPageEditError.unknownPage
        }
        let links = try identities.pageIDs.flatMap { try PDFPageLinks.read(on: $0, in: identities, touching: id) }
        let bytes = try PDFPageMutator(identities: identities).dataForExtraction([id])
        func clearingDestination(_ node: OutlineNode) -> OutlineNode {
            var copy = node
            if copy.anchor?.pageID == id { copy.anchor = nil }
            copy.children = node.children.map(clearingDestination)
            return copy
        }
        let snapshot = PageSnapshot(id: id, index: index, data: bytes, annotations: annotationsByPage[id, default: []],
                                    outlineBeforeRemoval: outlineNodes, outlineAfterRemoval: outlineNodes.map(clearingDestination),
                                    links: links)
        let command = EditCommand.deletePage(snapshot)
        try perform(command, restoring: UUID(), actionName: command.actionName)
    }

    public func rotatePage(_ id: PageID, by delta: Int) throws {
        guard delta == 90 || delta == -90 else { throw PDFPageEditError.invalidRotation }
        guard let page = identities.page(for: id) else { throw PDFPageEditError.unknownPage }
        let before = page.rotation
        try apply(.rotatePage(id: id, before: before, after: (before % 360 + delta + 360) % 360))
    }

    public func rotatePages(_ ids: [PageID], by delta: Int) throws {
        guard delta == 90 || delta == -90 else { throw PDFPageEditError.invalidRotation }
        let unique = orderedUnique(ids)
        guard !unique.isEmpty else { return }
        if unique.count == 1 {
            try rotatePage(unique[0], by: delta)
            return
        }
        let commands: [EditCommand] = try unique.map { id in
            guard let page = identities.page(for: id) else { throw PDFPageEditError.unknownPage }
            let before = page.rotation
            return .rotatePage(id: id, before: before, after: (before % 360 + delta + 360) % 360)
        }
        undoManager.beginUndoGrouping()
        defer {
            undoManager.setActionName(delta > 0 ? "Rotate Pages Right" : "Rotate Pages Left")
            undoManager.endUndoGrouping()
        }
        for command in commands { try apply(command) }
    }

    public func deletePages(_ ids: [PageID]) throws {
        let unique = orderedUnique(ids)
        guard !unique.isEmpty else { return }
        guard unique.count < document.pageCount else {
            throw DocumentStoreError.invalidEdit("A PDF document must retain at least one page.")
        }
        if unique.count == 1 {
            try deletePage(unique[0])
            return
        }
        undoManager.beginUndoGrouping()
        defer {
            undoManager.setActionName("Delete Pages")
            undoManager.endUndoGrouping()
        }
        // Delete in descending document order so earlier page indices remain valid.
        for id in unique.reversed() { try deletePage(id) }
    }

    public func duplicatePages(_ ids: [PageID]) throws -> [PageID] {
        let unique = orderedUnique(ids)
        guard !unique.isEmpty else { return [] }
        let mutator = PDFPageMutator(identities: identities)
        guard let lastID = unique.last, let lastIndex = identities.index(of: lastID) else {
            throw PDFPageEditError.unknownPage
        }
        let start = lastIndex + 1
        var snapshots: [PageSnapshot] = []
        for (offset, sourceID) in unique.enumerated() {
            let snapshot = try autoreleasepool { () throws -> PageSnapshot in
                guard let page = identities.page(for: sourceID) else { throw PDFPageEditError.unknownPage }
                let newID = PageID()
                let records = PDFAnnotationCodec.read(from: page, pageID: newID)
                let bytes = try mutator.dataForExtraction([sourceID])
                return PageSnapshot(
                    id: newID, index: start + offset, data: bytes, annotations: records,
                    outlineBeforeRemoval: outlineNodes, outlineAfterRemoval: outlineNodes, links: []
                )
            }
            snapshots.append(snapshot)
        }
        var inserted: [PageID] = []
        do {
            for snapshot in snapshots {
                try EditReplay.apply(.insertPage(snapshot), to: identities)
                inserted.append(snapshot.id)
            }
        } catch {
            for id in inserted.reversed() { try mutator.delete(id) }
            throw error
        }
        undoManager.beginUndoGrouping()
        for snapshot in snapshots {
            record(.insertPage(snapshot), restoring: UUID(), actionName: unique.count == 1 ? "Duplicate Page" : "Duplicate Pages")
        }
        undoManager.endUndoGrouping()
        return inserted
    }

    @discardableResult
    public func insertBlankPage(after pageID: PageID?, size: CGSize? = nil) throws -> PageID {
        let insertIndex: Int
        let referenceSize: CGSize
        if let pageID {
            guard let idx = identities.index(of: pageID), let page = identities.page(for: pageID) else {
                throw PDFPageEditError.unknownPage
            }
            insertIndex = idx + 1
            let crop = page.bounds(for: .cropBox).size
            referenceSize = size ?? (page.rotation.isMultiple(of: 180) ? crop : CGSize(width: crop.height, height: crop.width))
        } else {
            insertIndex = document.pageCount
            referenceSize = size ?? CGSize(width: 612, height: 792)
        }
        let width = max(72, referenceSize.width.isFinite ? referenceSize.width : 612)
        let height = max(72, referenceSize.height.isFinite ? referenceSize.height : 792)
        let buffer = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: width, height: height)
        guard let consumer = CGDataConsumer(data: buffer),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw DocumentStoreError.invalidEdit("Could not create a blank PDF page.")
        }
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let newID = PageID()
        let snapshot = PageSnapshot(
            id: newID, index: insertIndex, data: buffer as Data, annotations: [],
            outlineBeforeRemoval: outlineNodes, outlineAfterRemoval: outlineNodes, links: []
        )
        try perform(.insertPage(snapshot), restoring: UUID(), actionName: "Insert Blank Page")
        return newID
    }

    private func orderedUnique(_ ids: [PageID]) -> [PageID] {
        var seen = Set<PageID>()
        return ids.compactMap { id -> (Int, PageID)? in
            guard seen.insert(id).inserted, let idx = identities.index(of: id) else { return nil }
            return (idx, id)
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// A nil anchor appends to the document. Each imported page keeps its ID through undo and redo.
    public func insertPages(from sourceURL: URL, after pageID: PageID?) throws {
        let start: Int
        if let pageID {
            guard let index = identities.index(of: pageID) else { throw PDFPageEditError.unknownPage }
            start = index + 1
        } else {
            start = document.pageCount
        }
        guard let source = PDFDocument(url: sourceURL) else { throw DocumentStoreError.unreadable(sourceURL) }
        guard !source.isLocked else { throw DocumentStoreError.locked }
        guard source.pageCount > 0 else { throw DocumentStoreError.invalidEdit("The selected PDF has no pages.") }
        let sourceIDs = PageIdentityTable(document: source)
        let sourcePages = PDFPageMutator(identities: sourceIDs)
        var linksByInsertion: [Int: [PageLink]] = [:]
        for (index, id) in sourceIDs.pageIDs.enumerated() {
            for link in try PDFPageLinks.read(on: id, in: sourceIDs) {
                guard let target = sourceIDs.index(of: link.destination.pageID) else { throw PDFPageEditError.unknownPage }
                // Bind a forward reference as soon as both endpoints have been inserted.
                linksByInsertion[max(index, target), default: []].append(link)
            }
        }
        let snapshots = try sourceIDs.pageIDs.enumerated().map { offset, id in
            try autoreleasepool {
                guard let page = sourceIDs.page(for: id) else { throw PDFPageEditError.unknownPage }
                let records = PDFAnnotationCodec.read(from: page, pageID: id)
                return try PageSnapshot(id: id, index: start + offset, data: sourcePages.dataForExtraction([id]),
                                        annotations: records, outlineBeforeRemoval: outlineNodes,
                                        outlineAfterRemoval: outlineNodes, links: linksByInsertion[offset, default: []])
            }
        }

        // Publish one undo group only after every native insertion succeeds. A failed import
        // leaves the prior redo stack and journal intact, including an unsaved edit checkpoint.
        var inserted: [PageID] = []
        do {
            for snapshot in snapshots {
                try EditReplay.apply(.insertPage(snapshot), to: identities)
                inserted.append(snapshot.id)
            }
        } catch {
            let pages = PDFPageMutator(identities: identities)
            for id in inserted.reversed() { try pages.delete(id) }
            throw error
        }
        undoManager.beginUndoGrouping()
        for snapshot in snapshots {
            record(.insertPage(snapshot), restoring: UUID(), actionName: "Insert PDF")
        }
        undoManager.endUndoGrouping()
    }

    public func extractPages(_ ids: [PageID], to destinationURL: URL) throws {
        guard !ids.isEmpty else { throw DocumentStoreError.invalidEdit("Choose at least one page to extract.") }
        guard !isEditingFile(at: destinationURL) else {
            throw DocumentStoreError.invalidEdit("Choose a separate file for the extracted pages.")
        }
        let bytes = try PDFPageMutator(identities: identities).dataForExtraction(ids)
        try bytes.write(to: destinationURL, options: .atomic)
    }

    public func isEditingFile(at candidate: URL) -> Bool {
        if url.standardizedFileURL.resolvingSymlinksInPath() == candidate.standardizedFileURL.resolvingSymlinksInPath() {
            return true
        }
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let source = try? url.resourceValues(forKeys: keys).fileResourceIdentifier,
              let other = try? candidate.resourceValues(forKeys: keys).fileResourceIdentifier else { return false }
        return source.isEqual(other)
    }

    private func perform(_ command: EditCommand, restoring nextState: UUID, actionName: String,
                         annotationIndex: Int? = nil) throws {
        // A stale command must leave both the document and the undo stack untouched.
        switch command {
        case let .replaceOutline(before, _):
            guard before == outlineNodes else { throw DocumentStoreError.staleEdit }
        case .updateAnnotation(let before, _), .removeAnnotation(let before):
            guard annotationsByPage[before.pageID]?.first(where: { $0.id == before.id }) == before else {
                throw DocumentStoreError.staleEdit
            }
        case let .deletePage(page):
            guard page.outlineBeforeRemoval == outlineNodes,
                  annotationsByPage[page.id, default: []] == page.annotations else { throw DocumentStoreError.staleEdit }
        case let .insertPage(page):
            guard page.outlineAfterRemoval == outlineNodes else { throw DocumentStoreError.staleEdit }
        default: break
        }
        let removedIndex: Int?
        if case let .removeAnnotation(record) = command, let page = identities.page(for: record.pageID) {
            removedIndex = page.annotations.filter { $0.type != "Popup" }.firstIndex {
                $0.value(forAnnotationKey: .name) as? String == record.id
            }
        } else { removedIndex = nil }
        try EditReplay.apply(command, to: identities, annotationIndex: annotationIndex)
        record(command, restoring: nextState, actionName: actionName,
               annotationIndex: annotationIndex, removedIndex: removedIndex)
    }

    private func record(_ command: EditCommand, restoring nextState: UUID, actionName: String,
                        annotationIndex: Int? = nil, removedIndex: Int? = nil) {
        switch command {
        case let .replaceOutline(_, after): outlineNodes = after
        case let .addAnnotation(record):
            let native = identities.page(for: record.pageID)?.annotations.filter { PDFAnnotationCodec.kind(of: $0) != nil }
            let index = native?.firstIndex { $0.value(forAnnotationKey: .name) as? String == record.id }
            let count = annotationsByPage[record.pageID]?.count ?? 0
            annotationsByPage[record.pageID, default: []].insert(record, at: min(index ?? count, count))
        case let .updateAnnotation(_, after):
            if let index = annotationsByPage[after.pageID]?.firstIndex(where: { $0.id == after.id }) {
                annotationsByPage[after.pageID]?[index] = after
            }
        case let .removeAnnotation(record):
            annotationsByPage[record.pageID]?.removeAll { $0.id == record.id }
        case let .deletePage(page):
            annotationsByPage.removeValue(forKey: page.id)
            outlineNodes = page.outlineAfterRemoval
        case let .insertPage(page):
            annotationsByPage[page.id] = page.annotations
            outlineNodes = page.outlineBeforeRemoval
        case .rotatePage, .reorderPages: break
        }

        let previous = stateID
        stateID = nextState
        revision += 1
        switch command {
        case .replaceOutline:
            lastModifiedPageIDs = []
        case .addAnnotation(let record), .removeAnnotation(let record):
            pageContentRevision += 1
            pageRevisions[record.pageID, default: 0] += 1
            lastModifiedPageIDs = [record.pageID]
        case .updateAnnotation(_, let record):
            pageContentRevision += 1
            pageRevisions[record.pageID, default: 0] += 1
            lastModifiedPageIDs = [record.pageID]
        case .rotatePage(let id, _, _):
            pageContentRevision += 1
            pageLayoutRevision += 1
            pageRevisions[id, default: 0] += 1
            lastModifiedPageIDs = [id]
        case .deletePage(let page):
            pageContentRevision += 1
            pageLayoutRevision += 1
            pageTextRevision += 1
            pageRevisions.removeValue(forKey: page.id)
            lastModifiedPageIDs = []
        case .insertPage(let page):
            pageContentRevision += 1
            pageLayoutRevision += 1
            pageTextRevision += 1
            pageRevisions[page.id, default: 0] += 1
            lastModifiedPageIDs = [page.id]
        case .reorderPages:
            pageContentRevision += 1
            pageLayoutRevision += 1
            pageTextRevision += 1
            lastModifiedPageIDs = []
        }
        journal.append(RevisionedEdit(revision: revision, command: command, annotationIndex: annotationIndex))
        lastUndoError = nil
        let group = undoManager.groupingLevel == 0 && !undoManager.isUndoing && !undoManager.isRedoing
        if group { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { session in
            do { try session.perform(command.inverse, restoring: previous, actionName: actionName,
                                     annotationIndex: removedIndex) }
            catch { session.lastUndoError = error.localizedDescription }
        }
        undoManager.setActionName(actionName)
        if group { undoManager.endUndoGrouping() }
    }

    public func makeSaveSnapshot() -> DocumentSaveSnapshot {
        DocumentSaveSnapshot(sourceURL: url, revision: revision, sourceData: baseData, sourcePageIDs: basePageIDs,
                             sourceAnnotations: baseAnnotations, edits: journal, expectedPageIDs: identities.pageIDs,
                             expectedOutline: outlineNodes, expectedAnnotations: annotationsByPage,
                             password: unlockPassword)
    }

    /// Immutable worker input for the revision captured at the start of the call.
    public func snapshotData() async throws -> Data {
        if !isDirty { return baseData }
        return try await worker.snapshotData(makeSaveSnapshot())
    }

    /// Thumbnails and search can share the saved bytes when only the outline has changed.
    public func pageSnapshotData() async throws -> Data {
        if pageContentRevision == baseContentRevision { return baseData }
        return try await snapshotData()
    }

    public func save(to target: URL? = nil) async throws {
        // Queue captures on the main actor, so a later Save observes the baseline published
        // by an earlier Save As (including edits or undos made while its worker was busy).
        while let previous = activeSave { _ = await previous.result }
        let snapshot = makeSaveSnapshot()
        let checkpoint = stateID
        let savedContent = pageContentRevision
        let destination = target ?? url
        isSaving = true
        let job = Task { @MainActor in
            defer {
                self.activeSave = nil
                self.isSaving = false
            }
            let published = try await worker.save(snapshot, to: destination)
            baseData = published
            baseContentRevision = savedContent
            basePageIDs = snapshot.expectedPageIDs
            baseAnnotations = snapshot.expectedAnnotations
            journal.removeAll { $0.revision <= snapshot.revision }
            url = destination
            savedStateID = checkpoint
        }
        activeSave = job
        try await job.value
    }
}
