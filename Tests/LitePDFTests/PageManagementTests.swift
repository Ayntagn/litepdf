import AppKit
import CoreText
import DocumentStore
import PDFKit
import ReaderCore
import Testing
@testable import LitePDF

@MainActor struct PageManagementTests {
    private func directory() throws -> URL {
        let result = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-pages-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    private func pdf(_ labels: [String], at url: URL) throws -> DocumentSession {
        var box = CGRect(x: 0, y: 0, width: 280, height: 400)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for label in labels {
            context.beginPDFPage(nil)
            let text = NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 14)])
            context.textPosition = CGPoint(x: 24, y: 320)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            context.endPDFPage()
        }
        context.closePDF()
        return try DocumentSession(url: url)
    }

    private func labels(_ document: PDFDocument) -> [String] {
        (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    @Test func importedPagesUndoAndRedoAsOneEditAndReopenWithTheirContents() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try pdf(["First", "Last"], at: dir.appendingPathComponent("Book.pdf"))
        let source = try pdf(["Inserted A", "Inserted B"], at: dir.appendingPathComponent("Insert.pdf"))
        let sourcePage = source.identities.pageIDs[1]
        let note = AnnotationRecord(id: "imported-note", pageID: sourcePage, kind: .rectangle,
                                    bounds: CGRect(x: 30, y: 80, width: 60, height: 24),
                                    color: AnnotationColor.blue.color(for: .rectangle), contents: "/Imported 注释")
        try source.apply(.addAnnotation(note))
        try source.rotatePage(sourcePage, by: -90)
        try await source.save()
        let sourceData = try Data(contentsOf: source.url)
        let original = session.identities.pageIDs
        let bookmark = OutlineNode(title: "Last chapter", anchor: PageAnchor(pageID: original[1]))
        try session.apply(.replaceOutline(before: [], after: [bookmark]))
        try await session.save()
        session.undoManager.removeAllActions()

        try session.insertPages(from: source.url, after: original[0])
        let inserted = session.identities.pageIDs
        #expect(inserted.count == 4 && inserted[0] == original[0] && inserted[3] == original[1])
        #expect(Set(inserted).count == 4 && Set(inserted).isDisjoint(with: source.identities.pageIDs))
        #expect(labels(session.document) == ["First", "Inserted A", "Inserted B", "Last"])
        #expect(session.annotationsByPage[inserted[2]]?.first?.contents == note.contents)
        #expect(session.identities.page(for: inserted[2])?.rotation == 270)
        #expect(session.undoManager.undoActionName == "Insert PDF")
        session.undoManager.undo()
        #expect(session.identities.pageIDs == original && !session.isDirty)
        #expect(!session.undoManager.canUndo && session.undoManager.canRedo && session.lastUndoError == nil)
        session.undoManager.redo()
        #expect(session.identities.pageIDs == inserted && session.isDirty && session.lastUndoError == nil)
        try await session.save()
        let saved = try #require(PDFDocument(url: session.url))
        #expect(labels(saved) == ["First", "Inserted A", "Inserted B", "Last"])
        #expect(saved.page(at: 2)?.rotation == 270)
        let importedNote = saved.page(at: 2)?.annotations.first { $0.value(forAnnotationKey: .name) as? String == note.id }
        #expect(importedNote?.contents == note.contents)
        #expect(saved.outlineRoot?.child(at: 0)?.destination?.page === saved.page(at: 3))
        #expect(try Data(contentsOf: source.url) == sourceData)
        session.undoManager.undo()
        #expect(session.identities.pageIDs == original && session.isDirty)
        session.undoManager.redo()
        #expect(session.identities.pageIDs == inserted && !session.isDirty)
    }

    @Test func extractionUsesEditedPagesInRequestedOrderAndPreservesFilesOnFailure() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try pdf(["First", "Middle", "Last"], at: dir.appendingPathComponent("Book.pdf"))
        let sourceBytes = try Data(contentsOf: session.url)
        let ids = session.identities.pageIDs
        try session.rotatePage(ids[2], by: 90)
        let destination = dir.appendingPathComponent("Extracted.pdf")
        try session.extractPages([ids[2], ids[0]], to: destination)
        let extracted = try #require(PDFDocument(url: destination))
        #expect(labels(extracted) == ["Last", "First"] && extracted.page(at: 0)?.rotation == 90)
        #expect(session.identities.pageIDs == ids && session.isDirty)
        let extractedBytes = try Data(contentsOf: destination)
        #expect(throws: (any Error).self) { try session.extractPages([ids[0], PageID()], to: destination) }
        #expect(throws: (any Error).self) { try session.extractPages([], to: destination) }
        #expect(throws: (any Error).self) { try session.extractPages([ids[0]], to: session.url) }
        let alias = dir.appendingPathComponent("Book alias.pdf")
        try FileManager.default.linkItem(at: session.url, to: alias)
        #expect(throws: (any Error).self) { try session.extractPages([ids[0]], to: alias) }
        #expect(try Data(contentsOf: session.url) == sourceBytes)
        #expect(try Data(contentsOf: destination) == extractedBytes)
        session.undoManager.undo()
        let invalidURL = dir.appendingPathComponent("Invalid.pdf")
        try Data("invalid".utf8).write(to: invalidURL)
        #expect(throws: (any Error).self) { try session.insertPages(from: invalidURL, after: ids[0]) }
        #expect(throws: (any Error).self) { try session.insertPages(from: session.url, after: PageID()) }
        #expect(!session.isDirty && session.undoManager.canRedo && session.identities.pageIDs == ids)
        try session.deletePage(ids[0])
        session.undoManager.undo()
        #expect(session.identities.pageIDs == ids)
        session.undoManager.redo()
        try await session.save()
        #expect(labels(try #require(PDFDocument(url: session.url))) == ["Middle", "Last"])
    }

    @Test func thumbnailDragUsesLocalPageIDAndOriginalTableGaps() async throws {
        _ = NSApplication.shared
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try pdf(["A", "B", "C"], at: dir.appendingPathComponent("Book.pdf"))
        let ids = session.identities.pageIDs
        let thumbnails = ThumbnailSidebarViewController()
        _ = thumbnails.view
        thumbnails.setSession(session)
        let table = thumbnails.table
        let token = try #require(table.dataSource?.tableView?(table, pasteboardWriterForRow: 0) as? NSPasteboardItem)
        #expect(token.string(forType: .init("dev.litepdf.thumbnail-page-id")) == ids[0].rawValue.uuidString)
        #expect(!thumbnails.movePage(from: NSTableView(), item: token, beforeRow: 3))
        #expect(!thumbnails.movePage(from: table, item: token, beforeRow: 1))
        #expect(!thumbnails.movePage(from: table, item: token, beforeRow: 4))
        #expect(!session.undoManager.canUndo)
        #expect(thumbnails.movePage(from: table, item: token, beforeRow: 3))
        #expect(session.identities.pageIDs == [ids[1], ids[2], ids[0]])
        #expect(table.selectedRow == 2)
        session.undoManager.undo()
        #expect(session.identities.pageIDs == ids && !session.isDirty)
        session.undoManager.redo()
        try await session.save()
        #expect(labels(try #require(PDFDocument(url: session.url))) == ["B", "C", "A"])
        #expect(thumbnails.movePage(from: table, item: token, beforeRow: 0))
        #expect(session.identities.pageIDs == ids)
    }

    @Test func pageAndThumbnailMenusRotateDeleteAndUndoOffscreen() async {
        await #expect(processExitsWith: .success) { @MainActor in
            try PageManagementTests().exerciseMenus()
            exit(EXIT_SUCCESS)
        }
    }

    private func exerciseMenus() throws {
        let app = NSApplication.shared
        let delegate = AppDelegate(arguments: [])
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification, object: app))
        let pageMenu = try #require(app.mainMenu?.item(withTitle: "Page")?.submenu)
        let menuDelete = try #require(pageMenu.item(withTitle: "Delete Current Page"))
        let menuRight = try #require(pageMenu.item(withTitle: "Rotate Right"))
        let menuLeft = try #require(pageMenu.item(withTitle: "Rotate Left"))
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try pdf(["One", "Two"], at: dir.appendingPathComponent("Book.pdf"))
        let reader = ReaderWindowController()
        let window = try #require(reader.window)
        try #require(!reader.validateMenuItem(menuDelete))
        reader.display(session)
        let ids = session.identities.pageIDs
        reader.pdf.go(to: try #require(session.identities.page(for: ids[0])))
        let table = reader.sidebar.thumbnails.table
        func menu(at row: Int) throws -> NSMenu {
            let rect = table.rect(ofRow: row)
            let point = table.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            return try #require(table.menu(for: event))
        }
        func act(_ item: NSMenuItem?) throws {
            let item = try #require(item)
            let action = try #require(item.action)
            if let target = item.target {
                try #require(app.sendAction(action, to: target, from: item))
            } else {
                try #require(window.tryToPerform(action, with: item))
            }
        }
        let clicked = try menu(at: 1)
        try #require(clicked.items.map(\.title) == ["Rotate Right (90°)", "Rotate Left (90°)", "Insert PDF After Page…",
                                                 "Extract Page…", "Delete Page"])
        try #require(menuRight.keyEquivalent == "r" && menuRight.keyEquivalentModifierMask == .command)
        try #require(menuLeft.keyEquivalent == "r" && menuLeft.keyEquivalentModifierMask == [.shift, .command])
        try act(menuRight)
        try #require(session.identities.page(for: ids[0])?.rotation == 90)
        try act(menuLeft)
        try #require(session.identities.page(for: ids[0])?.rotation == 0)
        try act(clicked.item(withTitle: "Rotate Left (90°)"))
        try #require(session.identities.page(for: ids[1])?.rotation == 270)
        try act(clicked.item(withTitle: "Rotate Right (90°)"))
        try #require(session.identities.page(for: ids[1])?.rotation == 0)
        try #require(reader.validateMenuItem(menuDelete) && clicked.item(withTitle: "Delete Page")?.isEnabled == true)
        try act(clicked.item(withTitle: "Delete Page"))
        try #require(session.identities.pageIDs == [ids[0]])
        try #require(!reader.validateMenuItem(menuDelete))
        try #require(try menu(at: 0).item(withTitle: "Delete Page")?.isEnabled == false)
        reader.deleteCurrentPage(nil)
        try #require(session.document.pageCount == 1)
        session.undoManager.undo()
        try #require(session.identities.pageIDs == ids && labels(session.document) == ["One", "Two"])
        session.undoManager.redo()
        try #require(session.identities.pageIDs == [ids[0]] && session.lastUndoError == nil)
    }

    @Test func extractionRangeDefaultsToTheCurrentPageAndValidatesAsYouType() {
        _ = NSApplication.shared
        let prompt = ExtractionRangePrompt(pageCount: 5, currentIndex: 2)
        #expect(prompt.field.stringValue == "3" && prompt.indices == [2])
        let changed = Notification(name: NSControl.textDidChangeNotification, object: prompt.field)
        prompt.field.stringValue = "2-3, 1"
        prompt.field.delegate?.controlTextDidChange?(changed)
        #expect(prompt.indices == [0, 1, 2] && prompt.alert.buttons[0].isEnabled)
        prompt.field.stringValue = "1, 6"
        prompt.field.delegate?.controlTextDidChange?(changed)
        #expect(prompt.indices.isEmpty && !prompt.alert.buttons[0].isEnabled)
    }

    private func linkedPDF(at url: URL, forwardMode: String = "/XYZ 37.123456789 211.7654321 1.23456789") throws {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] /Resources << >> /Annots [5 0 R 6 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 220 330] /Resources << >> /Annots [7 0 R] >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 200 80 225] /NM (forward) /A << /S /GoTo /D [4 0 R \(forwardMode)] >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 150 80 175] /NM (web) /A << /S /URI /URI (https://example.org/manual) >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 90 80 110] /NM (back) /Dest [3 0 R /XYZ 21 85 2] >>"
        ]
        var contents = "%PDF-1.4\n"
        var offsets = [Int]()
        for (index, object) in objects.enumerated() {
            offsets.append(contents.utf8.count)
            contents += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = contents.utf8.count
        contents += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { contents += String(format: "%010d 00000 n \n", offset) }
        contents += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        try Data(contents.utf8).write(to: url)
    }

    private func checkLinks(in pdf: PDFDocument, first: Int, second: Int?) throws {
        func link(_ name: String, on index: Int) throws -> PDFAnnotation {
            try #require(pdf.page(at: index)?.annotations.first { $0.value(forAnnotationKey: .name) as? String == name })
        }
        func target(_ annotation: PDFAnnotation) -> PDFDestination? {
            (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
        }
        let forward = try link("forward", on: first)
        let web = try link("web", on: first)
        #expect((web.action as? PDFActionURL)?.url?.absoluteString == "https://example.org/manual")
        if let second {
            let destination = try #require(target(forward))
            #expect(destination.page === pdf.page(at: second))
            #expect(abs(destination.point.x - 37.123456789) < 0.001 && abs(destination.point.y - 211.7654321) < 0.001)
            #expect(abs(destination.zoom - 1.23456789) < 0.0001)
            let back = try #require(target(try link("back", on: second)))
            #expect(back.page === pdf.page(at: first))
            #expect(back.point == CGPoint(x: 21, y: 85) && back.zoom == 2)
        } else {
            #expect(forward.action == nil && forward.destination == nil)
        }
    }

    @Test func internalLinksFollowBothImportedPagesAcrossUndoExtractionAndSave() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Links.pdf")
        try linkedPDF(at: source)
        let session = try pdf(["Front", "Back"], at: dir.appendingPathComponent("Book.pdf"))
        try session.insertPages(from: source, after: session.identities.pageIDs[0])
        let ids = session.identities.pageIDs
        try checkLinks(in: session.document, first: 1, second: 2)
        session.undoManager.undo()
        #expect(session.document.pageCount == 2)
        session.undoManager.redo()
        try checkLinks(in: session.document, first: 1, second: 2)
        try await session.save()
        try checkLinks(in: #require(PDFDocument(url: session.url)), first: 1, second: 2)

        let extract = dir.appendingPathComponent("Extract.pdf")
        try session.extractPages([ids[2], ids[1]], to: extract)
        try checkLinks(in: #require(PDFDocument(url: extract)), first: 1, second: 0)
        try session.extractPages([ids[1]], to: extract)
        try checkLinks(in: #require(PDFDocument(url: extract)), first: 0, second: nil)
        try session.deletePage(ids[2])
        try checkLinks(in: session.document, first: 1, second: nil)
        try await session.save()
        try checkLinks(in: #require(PDFDocument(url: session.url)), first: 1, second: nil)
        session.undoManager.undo()
        try checkLinks(in: session.document, first: 1, second: 2)
        try await session.save()
        try checkLinks(in: #require(PDFDocument(url: session.url)), first: 1, second: 2)
    }

    @Test func unsupportedLinkModeLeavesTheDocumentAndDestinationUntouched() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Fit.pdf")
        try linkedPDF(at: url, forwardMode: "/FitH 211")
        let session = try pdf(["Original"], at: dir.appendingPathComponent("Book.pdf"))
        #expect(throws: (any Error).self) { try session.insertPages(from: url, after: session.identities.pageIDs[0]) }
        #expect(session.document.pageCount == 1 && !session.isDirty && !session.undoManager.canUndo)
        let source = try DocumentSession(url: url)
        let output = dir.appendingPathComponent("existing.pdf")
        let original = Data("previous contents".utf8)
        try original.write(to: output)
        #expect(throws: (any Error).self) { try source.extractPages(source.identities.pageIDs, to: output) }
        #expect(try Data(contentsOf: output) == original)
        try source.extractPages([source.identities.pageIDs[0]], to: output)
        try checkLinks(in: #require(PDFDocument(url: output)), first: 0, second: nil)
        #expect(throws: (any Error).self) { try source.deletePage(source.identities.pageIDs[1]) }
        #expect(!source.isDirty && source.document.pageCount == 2 && !source.undoManager.canUndo)
    }
}
