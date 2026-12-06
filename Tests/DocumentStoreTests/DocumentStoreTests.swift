import AppKit
import DocumentStore
import Observation
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing

private struct Fixture {
    let directory: URL
    let source: URL

    init(pages: Int = 1, withAnnotations: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-Store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        source = directory.appendingPathComponent("Original.pdf")
        var box = CGRect(x: 0, y: 0, width: 360, height: 500)
        let context = try #require(CGContext(source as CFURL, mediaBox: &box, nil))
        for index in 0..<pages {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: index + 10, y: 12, width: 20, height: 22))
            context.endPDFPage()
        }
        context.closePDF()
        if withAnnotations {
            let doc = try #require(PDFDocument(url: source))
            let page = try #require(doc.page(at: 0))
            let link = PDFAnnotation(bounds: CGRect(x: 14, y: 18, width: 38, height: 16), forType: .link, withProperties: nil)
            link.url = URL(string: "https://example.org/book")
            link.setValue("existing-link", forAnnotationKey: .name)
            page.addAnnotation(link)
            let unnamed = PDFAnnotation(bounds: CGRect(x: 20, y: 70, width: 20, height: 20), forType: .text, withProperties: nil)
            unnamed.contents = "Original"
            page.addAnnotation(unnamed)
            let annotated = directory.appendingPathComponent("Annotated.pdf")
            try #require(doc.write(to: annotated))
            _ = try FileManager.default.replaceItemAt(source, withItemAt: annotated)
        }
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor struct DocumentStoreTests {
    @Test func structuralSavesAndExtractionKeepEachStickyNotesOwnPopup() async throws {
        let fixture = try Fixture(pages: 2)
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let page = session.identities.pageIDs[1]
        // Coincident notes must still link to different popup objects. The text includes PDF tokens.
        let comments = ["/Popup 123 0 R (draft)", "/Parent 45 0 R 中文"]
        for (index, comment) in comments.enumerated() {
            try session.apply(.addAnnotation(note("note-\(index)", on: page, text: comment)))
        }
        try session.apply(.replaceOutline(before: [], after: [OutlineNode(title: "Notes", anchor: PageAnchor(pageID: page))]))
        try await session.save()

        func checkPopups(_ file: URL, pageNumber: Int) throws {
            let doc = try #require(CGPDFDocument(file as CFURL))
            let dict = try #require(doc.page(at: pageNumber)?.dictionary)
            var annots: CGPDFArrayRef?
            try #require(CGPDFDictionaryGetArray(dict, "Annots", &annots))
            let array = try #require(annots)
            let entries = try (0..<CGPDFArrayGetCount(array)).map { index in
                var annotation: CGPDFDictionaryRef?
                try #require(CGPDFArrayGetDictionary(array, index, &annotation))
                return try #require(annotation)
            }
            var popups = Set<CGPDFDictionaryRef>()
            var contents = [String]()
            for annotation in entries {
                var name: UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(annotation, "Subtype", &name),
                      name.map({ String(cString: $0) }) == "Text" else { continue }
                var forward: CGPDFDictionaryRef?, back: CGPDFDictionaryRef?, value: CGPDFStringRef?
                try #require(CGPDFDictionaryGetDictionary(annotation, "Popup", &forward))
                let popup = try #require(forward)
                #expect(entries.contains(popup))
                #expect(popups.insert(popup).inserted)
                #expect(CGPDFDictionaryGetDictionary(popup, "Parent", &back) && back == annotation)
                try #require(CGPDFDictionaryGetString(annotation, "Contents", &value))
                contents.append(try #require(value.flatMap { CGPDFStringCopyTextString($0) as String? }))
            }
            #expect(contents == comments)
        }
        try checkPopups(fixture.source, pageNumber: 2)
        let copy = fixture.directory.appendingPathComponent("Copy.pdf")
        try await session.save(to: copy)
        try checkPopups(copy, pageNumber: 2)
        let extracted = fixture.directory.appendingPathComponent("Extracted.pdf")
        try session.extractPages([page], to: extracted)
        try checkPopups(extracted, pageNumber: 1)
    }

    private func note(_ id: String, on page: PageID, kind: AnnotationKind = .stickyNote, text: String) -> AnnotationRecord {
        AnnotationRecord(id: id, pageID: page, kind: kind, bounds: CGRect(x: 40.25, y: 120.5, width: kind == .stickyNote ? 24 : 134,
                                                           height: kind == .stickyNote ? 24 : 35),
                         color: RGBAColor(red: 0.9, green: 0.65, blue: 0.22), contents: text,
                         lineWidth: 2.25, fontSize: kind == .freeText ? 13 : nil)
    }

    @Test func verifiedSaveAsRestoresNamedLinksAndCoincidentComments() async throws {
        let fixture = try Fixture(pages: 2, withAnnotations: true)
        defer { fixture.clean() }
        let original = try Data(contentsOf: fixture.source)
        let session = try DocumentSession(url: fixture.source)
        let ids = session.identities.pageIDs
        let assigned = try #require(session.annotationsByPage[ids[0]]?.first)
        var changed = assigned
        changed.contents = "/formerly unnamed 中文"
        changed.bounds = CGRect(x: 20, y: 72, width: 88, height: 48)
        changed.color.alpha = 0.8
        try session.apply(.updateAnnotation(before: assigned, after: changed))
        let first = note("shape-alpha", on: ids[0], kind: .rectangle, text: "/First rectangle")
        let second = note("shape-beta", on: ids[0], kind: .rectangle, text: "/重叠")
        let free = note("free-text", on: ids[1], kind: .freeText, text: "/FreeText 批注")
        for record in [first, second, free] { try session.apply(.addAnnotation(record)) }
        let anchor = PageAnchor(pageID: ids[1], point: CGPoint(x: 32.25, y: 180.75))
        let tree = [OutlineNode(title: "Folder", isOpen: true, children: [
            OutlineNode(title: "章节", anchor: anchor, children: [OutlineNode(title: "Leaf", anchor: anchor)])
        ])]
        try session.apply(.replaceOutline(before: [], after: tree))
        #expect(session.makeSaveSnapshot().needsStructuralWrite)
        let target = fixture.directory.appendingPathComponent("Copy.pdf")
        try await session.save(to: target)
        #expect(try Data(contentsOf: fixture.source) == original)
        #expect(session.url == target)
        #expect(!session.isDirty && !session.isSaving)
        let result = try #require(PDFDocument(url: target))
        let page = try #require(result.page(at: 0))
        for item in [changed, first, second] {
            let found = try #require(page.annotations.first { $0.value(forAnnotationKey: .name) as? String == item.id })
            #expect(found.contents == item.contents)
        }
        #expect(page.annotations.first { $0.type == "Link" }?.value(forAnnotationKey: .name) as? String == "existing-link")
        let wideNote = try #require(PDFAnnotationCodec.read(from: page, pageID: ids[0]).first { $0.id == changed.id })
        #expect(wideNote.bounds == changed.bounds && wideNote.color.isClose(to: changed.color))
        let freeText = try #require(result.page(at: 1)?.annotations.first { $0.type == "FreeText" })
        #expect(freeText.contents == free.contents && freeText.font?.pointSize == 13)
        #expect(freeText.value(forAnnotationKey: .name) as? String == free.id)
        let folder = try #require(result.outlineRoot?.child(at: 0))
        #expect(folder.destination == nil && folder.label == "Folder" && folder.isOpen)
        let leaf = try #require(folder.child(at: 0)?.child(at: 0))
        #expect(leaf.label == "Leaf")
        #expect(leaf.destination?.page === result.page(at: 1))
        #expect(leaf.destination?.point == anchor.point)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).sorted() == ["Copy.pdf", "Original.pdf"])
    }

    @Test func sameFileSinglePageCreatesThenClearsBookmark() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let id = try #require(session.identities.id(at: 0))
        let node = OutlineNode(title: "一页", anchor: PageAnchor(pageID: id, point: CGPoint(x: 72.5, y: 430.25)))
        let old = try Data(contentsOf: fixture.source)
        let handle = try FileHandle(forReadingFrom: fixture.source)
        defer { try? handle.close() }
        try session.apply(.replaceOutline(before: [], after: [node]))
        try await session.save()
        #expect(try handle.readToEnd() == old)
        let saved = try #require(PDFDocument(url: fixture.source))
        #expect(saved.pageCount == 1)
        #expect(saved.outlineRoot?.child(at: 0)?.destination?.point == node.anchor?.point)
        try session.apply(.replaceOutline(before: [node], after: []))
        try await session.save()
        let cleared = try #require(PDFDocument(url: fixture.source))
        #expect(cleared.pageCount == 1)
        #expect(cleared.outlineRoot?.numberOfChildren ?? 0 == 0)
    }

    @Test func verificationFailureLeavesPriorTargetAndCleansStages() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let original = try Data(contentsOf: fixture.source)
        let state = session.makeSaveSnapshot()
        // The requested edit list is empty. An independent reader must reject this expectation.
        let inconsistent = DocumentSaveSnapshot(sourceURL: state.sourceURL, revision: state.revision,
            sourceData: state.sourceData, sourcePageIDs: state.sourcePageIDs, sourceAnnotations: state.sourceAnnotations,
            edits: [], expectedPageIDs: state.expectedPageIDs, expectedOutline: [OutlineNode(title: "Missing")],
            expectedAnnotations: state.expectedAnnotations)
        do {
            _ = try await AtomicSaveWorker().save(inconsistent, to: fixture.source)
            Issue.record("A PDF with the wrong bookmark tree was published.")
        } catch DocumentStoreError.verification(let detail) {
            #expect(detail.contains("bookmark"))
        }
        #expect(try Data(contentsOf: fixture.source) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == ["Original.pdf"])
    }

    @Test func undoRedoReturnToSavedStateAcrossLaterEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let id = try #require(session.identities.id(at: 0))
        let item = note("undo", on: id, text: "Version one")
        var edited = item
        edited.contents = "Version two"
        try session.apply(.addAnnotation(item))
        try await session.save()
        try session.apply(.updateAnnotation(before: item, after: edited))
        try session.apply(.removeAnnotation(edited))
        session.undoManager.undo()
        #expect(session.annotationsByPage[id] == [edited])
        session.undoManager.undo()
        #expect(session.annotationsByPage[id] == [item])
        #expect(!session.isDirty)
        session.undoManager.redo()
        session.undoManager.redo()
        #expect(session.isDirty && session.annotationsByPage[id]?.isEmpty == true)
        #expect(session.revision == 7 && session.lastUndoError == nil)
        try await session.save()
        #expect(PDFDocument(url: fixture.source)?.page(at: 0)?.annotations.allSatisfy {
            $0.value(forAnnotationKey: .name) as? String != "undo"
        } == true)
    }

    @Test func undoDuringSaveRetainsTheNewerRevisionAndDirtyState() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let id = try #require(session.identities.id(at: 0))
        let item = note("captured", on: id, text: "Captured")
        try session.apply(.addAnnotation(item))
        withObservationTracking {
            _ = session.isSaving
        } onChange: {
            MainActor.assumeIsolated { session.undoManager.undo() }
        }
        try await session.save()
        #expect(session.revision == 2 && session.isDirty)
        #expect(session.annotationsByPage[id]?.isEmpty == true)
        #expect(PDFDocument(url: fixture.source)?.page(at: 0)?.annotations.contains {
            $0.value(forAnnotationKey: .name) as? String == item.id
        } == true)
        let pending = try await session.snapshotData()
        #expect(PDFDocument(data: pending)?.page(at: 0)?.annotations.isEmpty == true)
        try await session.save()
        #expect(!session.isDirty)
        #expect(PDFDocument(url: fixture.source)?.page(at: 0)?.annotations.isEmpty == true)
    }

    @Test func undoRestoresOverlappingAnnotationsToTheirOriginalStackingOrder() async throws {
        let fixture = try Fixture(withAnnotations: true)
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let page = try #require(session.identities.id(at: 0))
        let bottom = note("bottom", on: page, kind: .rectangle, text: "/Under")
        let top = note("top", on: page, kind: .rectangle, text: "/Over")
        try session.apply(.addAnnotation(bottom))
        try session.apply(.addAnnotation(top))
        let expected = session.annotationsByPage[page, default: []]
        try await session.save()
        try session.apply(.removeAnnotation(bottom))
        session.undoManager.undo()
        #expect(!session.isDirty && session.annotationsByPage[page] == expected)
        // Save an unrelated change so the worker must replay the remove and inverse add.
        try session.apply(.rotatePage(id: page, before: 0, after: 90))
        try await session.save()
        let doc = try #require(PDFDocument(url: fixture.source))
        let reopened = try #require(doc.page(at: 0))
        let ids = reopened.annotations.filter { $0.type != "Popup" }.compactMap { $0.value(forAnnotationKey: .name) as? String }
        #expect(ids == ["existing-link"] + expected.map(\.id))
    }

    @Test func deletingABookmarkedPageCanRestoreItsAnchorAndAnnotation() async throws {
        let fixture = try Fixture(pages: 2, withAnnotations: true)
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let id = try #require(session.identities.id(at: 0))
        let node = OutlineNode(title: "Destination", anchor: PageAnchor(pageID: id, point: CGPoint(x: 17, y: 214.25)))
        let original = session.annotationsByPage[id, default: []]
        let item = note("returning", on: id, text: "/Restored")
        try session.apply(.addAnnotation(item))
        try session.apply(.replaceOutline(before: [], after: [node]))
        try session.deletePage(id)
        #expect(session.document.pageCount == 1 && session.outlineNodes.first?.anchor == nil)
        session.undoManager.undo()
        #expect(session.lastUndoError == nil)
        #expect(session.identities.id(at: 0) == id && session.document.pageCount == 2)
        #expect(session.outlineNodes == [node] && session.annotationsByPage[id] == original + [item])
        try await session.save()
        let doc = try #require(PDFDocument(url: fixture.source))
        #expect(doc.outlineRoot?.child(at: 0)?.destination?.page === doc.page(at: 0))
        #expect(doc.page(at: 0)?.annotations.first { $0.value(forAnnotationKey: .name) as? String == item.id }?.contents == item.contents)
        #expect(doc.page(at: 0)?.annotations.first { $0.type == "Link" }?.value(forAnnotationKey: .name) as? String == "existing-link")
    }
}

extension DocumentStoreTests {
    @Test func pageSnapshotsReuseTheSavedFileAcrossOutlineOnlyEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let source = try Data(contentsOf: fixture.source)
        let outline = [OutlineNode(title: "Reading list")]
        try session.apply(.replaceOutline(before: [], after: outline))
        #expect(try await session.pageSnapshotData() == source)
        #expect(PDFDocument(data: try await session.snapshotData())?.outlineRoot?.child(at: 0)?.label == "Reading list")

        let record = note("annotated", on: session.identities.pageIDs[0], text: "New comment")
        try session.apply(.addAnnotation(record))
        try await session.save()
        let saved = try Data(contentsOf: fixture.source)
        try session.apply(.replaceOutline(before: outline, after: []))
        #expect(try await session.pageSnapshotData() == saved)
    }

    @Test func revisionChannelsFollowEditsAndTheirInverses() throws {
        let fixture = try Fixture(pages: 2)
        defer { fixture.clean() }
        let session = try DocumentSession(url: fixture.source)
        let ids = session.identities.pageIDs
        func revisions() -> [DocumentRevision] {
            [session.revision, session.pageContentRevision, session.pageLayoutRevision, session.pageTextRevision]
        }

        let outline = [OutlineNode(title: "Folder")]
        try session.apply(.replaceOutline(before: [], after: outline))
        session.undoManager.undo()
        session.undoManager.redo()
        #expect(revisions() == [3, 0, 0, 0])

        let original = note("alpha", on: ids[0], text: "Original")
        var moved = original
        moved.bounds.origin.x += 10
        try session.apply(.addAnnotation(original))
        try session.apply(.updateAnnotation(before: original, after: moved))
        try session.apply(.removeAnnotation(moved))
        session.undoManager.undo()
        session.undoManager.redo()
        #expect(revisions() == [8, 5, 0, 0])
        #expect(throws: DocumentStoreError.self) { try session.apply(.removeAnnotation(moved)) }
        #expect(revisions() == [8, 5, 0, 0])

        try session.apply(.rotatePage(id: ids[0], before: 0, after: 90))
        #expect(revisions() == [9, 6, 1, 0])
        try session.apply(.reorderPages(before: ids, after: ids.reversed()))
        #expect(revisions() == [10, 7, 2, 1])
        try session.deletePage(ids[1])
        session.undoManager.undo()
        session.undoManager.redo()
        #expect(revisions() == [13, 10, 5, 4])
        #expect(session.lastUndoError == nil)
    }
}
