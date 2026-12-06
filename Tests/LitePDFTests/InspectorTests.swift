import AppKit
import DocumentStore
@testable import LitePDF
import PDFKit
import ReaderCore
import Testing

@MainActor struct InspectorTests {
    private func fixture() throws -> (DocumentSession, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Inspector-\(UUID()).pdf")
        var bounds = CGRect(x: 0, y: 0, width: 300, height: 400)
        let context = try #require(CGContext(url as CFURL, mediaBox: &bounds, nil))
        for _ in 0..<3 {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 4, y: 8, width: 2, height: 2))
            context.endPDFPage()
        }
        context.closePDF()
        return (try DocumentSession(url: url), url)
    }

    private func add(_ kind: AnnotationKind, page index: Int, to session: DocumentSession) throws -> AnnotationRecord {
        let pageID = try #require(session.identities.id(at: index))
        let record = AnnotationRecord(pageID: pageID, kind: kind,
            bounds: CGRect(x: 32, y: 84, width: 128, height: 32),
            color: AnnotationColor.yellow.color(for: kind), contents: "Page \(index + 1) comment",
            fontSize: kind == .freeText ? 12 : nil)
        try session.apply(.addAnnotation(record))
        return record
    }

    private func storedAppearance(at url: URL) throws -> String {
        let document = try #require(CGPDFDocument(url as CFURL))
        defer { withExtendedLifetime(document) {} }
        let page = try #require(document.page(at: 1)?.dictionary)
        var annotations: CGPDFArrayRef?
        var annotation: CGPDFDictionaryRef?
        var appearance: CGPDFStringRef?
        try #require(CGPDFDictionaryGetArray(page, "Annots", &annotations))
        let array = try #require(annotations)
        try #require(CGPDFArrayGetDictionary(array, 0, &annotation))
        let dictionary = try #require(annotation)
        try verifyAppearanceFonts(in: dictionary)
        try #require(CGPDFDictionaryGetString(dictionary, "DA", &appearance))
        let string = try #require(appearance)
        return try #require(CGPDFStringCopyTextString(string) as String?)
    }

    private func verifyAppearanceFonts(in annotation: CGPDFDictionaryRef) throws {
        var appearance: CGPDFDictionaryRef?, normal: CGPDFStreamRef?
        var resources: CGPDFDictionaryRef?, fonts: CGPDFDictionaryRef?
        try #require(CGPDFDictionaryGetDictionary(annotation, "AP", &appearance))
        let ap = try #require(appearance)
        try #require(CGPDFDictionaryGetStream(ap, "N", &normal))
        let stream = try #require(normal)
        let form = try #require(CGPDFStreamGetDictionary(stream))
        try #require(CGPDFDictionaryGetDictionary(form, "Resources", &resources))
        let resourceDictionary = try #require(resources)
        try #require(CGPDFDictionaryGetDictionary(resourceDictionary, "Font", &fonts))
        let fontDictionary = try #require(fonts)
        // PDFKit can create a TrueType stream with only /Length1 when it regenerates an
        // attached annotation in the ID-restoration stage. /Length is mandatory for a stream.
        var validLengths = true
        CGPDFDictionaryApplyBlock(fontDictionary, { _, object, _ in
            var font: CGPDFDictionaryRef?, descriptor: CGPDFDictionaryRef?, fontFile: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .dictionary, &font), let font,
               CGPDFDictionaryGetDictionary(font, "FontDescriptor", &descriptor), let descriptor,
               CGPDFDictionaryGetStream(descriptor, "FontFile2", &fontFile), let fontFile,
               let dictionary = CGPDFStreamGetDictionary(fontFile) {
                var length: CGPDFInteger = 0
                validLengths = validLengths && CGPDFDictionaryGetInteger(dictionary, "Length", &length) && length > 0
            }
            return true
        }, nil)
        #expect(validLengths)
    }

    private func host(_ inspector: AnnotationSidebarViewController) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let body = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = body
        inspector.view.frame = CGRect(x: 0, y: 0, width: 240, height: 400)
        body.addSubview(inspector.view)
        body.layoutSubtreeIfNeeded()
        return window
    }

    @Test func canvasAndTableShareASelectionAndOnlyTableGesturesNavigate() throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let note = try add(.stickyNote, page: 0, to: session)
        let arrow = try add(.arrow, page: 1, to: session)
        let text = try add(.freeText, page: 2, to: session)
        let inspector = AnnotationSidebarViewController()
        let canvas = InteractivePDFView(frame: .zero)
        defer { canvas.document = nil }
        inspector.connect(to: canvas)
        let binding = inspector.onSelection
        var navigation: [String?] = []
        inspector.onSelection = { id in navigation.append(id); binding?(id) }
        canvas.display(session)
        canvas.setMode(.singlePage)
        inspector.display(session)
        let window = host(inspector)
        defer { window.close() }

        inspector.setFilter(.notes)
        #expect(inspector.tableView.numberOfRows == 2)
        inspector.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        #expect(navigation == [text.id])
        #expect(canvas.selectedAnnotationID == text.id && inspector.selectedAnnotationID == text.id)
        #expect(canvas.currentPage === session.identities.page(for: text.pageID))
        #expect(inspector.editor?.record.id == text.id)

        canvas.selectAnnotation(arrow.id)
        #expect(navigation == [text.id])
        #expect(inspector.filter == .all && inspector.tableView.selectedRow == 1)
        #expect(inspector.editor?.record.id == arrow.id)
        #expect(canvas.currentPage === session.identities.page(for: text.pageID))
        inspector.display(session)
        #expect(inspector.tableView.selectedRow == 1 && navigation.count == 1)

        inspector.setFilter(.notes)
        #expect(canvas.selectedAnnotationID == nil && inspector.editor == nil && navigation.last == .some(nil))
        inspector.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        #expect(canvas.selectedAnnotationID == note.id && navigation.count == 3)
        #expect(canvas.currentPage === session.identities.page(for: note.pageID))
        canvas.selectAnnotation(nil)
        #expect(inspector.tableView.selectedRow == -1 && inspector.editor == nil && navigation.count == 3)

        let newMarkup = try add(.highlight, page: 1, to: session)
        canvas.selectAnnotation(newMarkup.id)
        #expect(inspector.tableView.numberOfRows == 4 && inspector.filter == .all)
        #expect(inspector.editor?.record.id == newMarkup.id && navigation.count == 3)
    }

    @Test func editorCommitsDraftsAcrossSelectionChangesAndEditsTheLatestGeometry() async throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let text = try add(.freeText, page: 0, to: session)
        let shape = try add(.rectangle, page: 1, to: session)
        let inspector = AnnotationSidebarViewController()
        inspector.display(session)
        inspector.selectAnnotation(text.id)
        let window = host(inspector)
        defer { window.close() }
        let editor = try #require(inspector.editor)
        editor.focusContents()
        editor.contents.string = "/note\nSecond line"
        var moved = text
        moved.bounds = text.bounds.offsetBy(dx: 7, dy: -11)
        try session.apply(.updateAnnotation(before: text, after: moved))
        inspector.display(session)
        #expect(inspector.editor === editor && editor.contents.string == "/note\nSecond line")
        editor.setSize(17.5)
        inspector.selectAnnotation(shape.id)
        let savedText = try #require(session.annotationsByPage[text.pageID]?.first)
        #expect(savedText.contents == "/note\nSecond line" && savedText.fontSize == 17.5 && savedText.bounds == moved.bounds)
        session.undoManager.undo()
        #expect(session.annotationsByPage[text.pageID]?.first?.contents == text.contents)
        session.undoManager.redo()
        #expect(session.annotationsByPage[text.pageID]?.first == savedText)

        let shapeEditor = try #require(inspector.editor)
        let revision = session.revision
        shapeEditor.chooseColor(.blue)
        shapeEditor.setSize(3.75)
        shapeEditor.setSize(-1)
        #expect(session.revision == revision + 2)
        let updated = try #require(session.annotationsByPage[shape.pageID]?.first)
        #expect(updated.color == AnnotationColor.blue.color(for: .rectangle) && updated.lineWidth == 3.75)
        shapeEditor.deleteAnnotation()
        #expect(inspector.editor == nil && inspector.tableView.selectedRow == -1 && inspector.tableView.numberOfRows == 1)
        session.undoManager.undo()
        #expect(session.annotationsByPage[shape.pageID] == [updated])
        session.undoManager.redo()
        #expect(session.annotationsByPage[shape.pageID]?.isEmpty == true)
        try await session.save()
        let reopened = try DocumentSession(url: file)
        let roundTrip = try #require(reopened.annotationsByPage.values.flatMap { $0 }.first)
        #expect(roundTrip.id == text.id && roundTrip.contents == savedText.contents)
        #expect(roundTrip.fontSize == savedText.fontSize && roundTrip.bounds == moved.bounds)
        #expect(try storedAppearance(at: file).contains("17.500000 Tf"))
    }

    @Test func unrelatedOutlineEditPreservesImportedFractionalFontResourceAndColor() async throws {
        // Build a conventional single-page PDF with a named font and custom default appearance
        // independently of PDFKit, whose font convenience setter rounds to an integer.
        let appearance = "0.1 0.3 0.6 rg /Helv 15.5 Tf"
        let stream = "BT \(appearance) 3 9 Td (Imported text) Tj ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R 7 0 R 8 0 R 9 0 R] "
                + "/Resources << /Font << /Helv 5 0 R >> >> >>",
            "<< /Type /Annot /Subtype /FreeText /Rect [20 100 170 135] /DA (\(appearance)) "
                + "/NM (imported) /Contents (Imported text) /AP << /N 6 0 R >> >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 150 35] /Resources << /Font << /Helv 5 0 R >> >> "
                + "/Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream",
            "<< /Type /Annot /Subtype /Link /Rect [18 100 36 116] /NM (link) /A << /S /URI /URI (https://example.org) >> >>",
            "<< /Type /Annot /Subtype /Text /Rect [21 104 45 128] /NM (note) /Contents (Overlapping note) >>",
            "<< /Type /Annot /Subtype /Square /Rect [18 101 80 128] /NM (square) /C [1 0 0] >>"
        ]
        var data = "%PDF-1.7\n"
        var offsets: [Int] = []
        for (i, object) in objects.enumerated() {
            offsets.append(data.utf8.count)
            data += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = data.utf8.count
        data += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { data += String(format: "%010d 00000 n \n", offset) }
        data += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Imported-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(data.utf8).write(to: url)
        let session = try DocumentSession(url: url)
        let imported = try #require(session.annotationsByPage.values.first?.first)
        #expect(imported.id == "imported" && imported.fontSize == 15.5)
        try session.apply(.replaceOutline(before: [], after: [OutlineNode(title: "Bookmark folder")]))
        try await session.save()
        #expect(try storedAppearance(at: url) == appearance)
        let reopened = try DocumentSession(url: url)
        let saved = try #require(reopened.annotationsByPage.values.first?.first)
        #expect(saved.id == imported.id && saved.contents == imported.contents && saved.fontSize == 15.5)
        #expect(reopened.outlineNodes.first?.title == "Bookmark folder")
        let page = try #require(reopened.document.page(at: 0))
        let ids = page.annotations.filter { $0.type != "Popup" }.compactMap { $0.value(forAnnotationKey: .name) as? String }
        #expect(ids == ["imported", "link", "note", "square"])
    }

    @Test func sharedEditorsRespectUndoAndKeepASeparateTypingHistory() throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let note = try add(.stickyNote, page: 0, to: session)
        let pane = AnnotationEditorViewController(session: session, record: note)
        let popover = AnnotationEditorViewController(session: session, record: note)
        _ = pane.view
        _ = popover.view
        #expect(pane.undoManager(for: pane.contents) !== session.undoManager)
        pane.contents.string = "Pending draft"
        popover.contents.string = "/Saved from the popover"
        popover.textDidEndEditing(Notification(name: NSText.didEndEditingNotification, object: popover.contents))
        let revision = session.revision
        pane.commitContents()
        #expect(session.revision == revision && pane.contents.string == "/Saved from the popover")
        session.undoManager.undo()
        let restored = try #require(session.annotationsByPage[note.pageID]?.first)
        pane.refresh(restored)
        popover.refresh(restored)
        #expect(pane.contents.string == note.contents && popover.contents.string == note.contents)
        let restoredRevision = session.revision
        pane.setSize(30)
        pane.chooseColor(.yellow)
        pane.commitContents()
        #expect(session.revision == restoredRevision)
    }

    @Test func everyKindAppearsInAllAndExactlyOneFilteredView() {
        let markups: [AnnotationKind] = [.highlight, .underline, .strikeOut]
        let notes: [AnnotationKind] = [.stickyNote, .freeText]
        let shapes: [AnnotationKind] = [.rectangle, .ellipse, .line, .arrow, .ink]
        for kind in AnnotationKind.allCases {
            #expect(AnnotationFilter.all.includes(kind))
            #expect(AnnotationFilter.markups.includes(kind) == markups.contains(kind))
            #expect(AnnotationFilter.notes.includes(kind) == notes.contains(kind))
            #expect(AnnotationFilter.shapesAndInk.includes(kind) == shapes.contains(kind))
        }
    }
}
