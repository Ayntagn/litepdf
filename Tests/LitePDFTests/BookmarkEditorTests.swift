import AppKit
import CoreText
import DocumentStore
import PDFKit
import ReaderCore
import Testing
@testable import LitePDF

@MainActor struct BookmarkEditorTests {
    private func document() throws -> (DocumentSession, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-bookmarks-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 360, height: 500)
        let context = try #require(CGContext(file as CFURL, mediaBox: &box, nil))
        for page in 1...3 {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 25, y: 240)
            let line = NSAttributedString(string: "Chapter \(page)", attributes: [.font: NSFont.systemFont(ofSize: 14)])
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.fill(CGRect(x: page * 10, y: 30, width: 20, height: 30))
            context.endPDFPage()
        }
        context.closePDF()
        return (try DocumentSession(url: file), file)
    }
}

extension BookmarkEditorTests {
    private func window(for controller: BookmarkSidebarViewController) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 490),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func nameField(_ editor: BookmarkSidebarViewController) throws -> NSTextField {
        let row = editor.outline.selectedRow
        try #require(row >= 0)
        let cell = editor.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
        return try #require(cell?.textField)
    }

    private func key(_ code: UInt16, text: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                     isARepeat: false, keyCode: code))
    }

    @Test func inlineRenameDestinationsAndDeleteRoundTrip() async throws {
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let editor = BookmarkSidebarViewController()
        editor.display(session)
        let window = window(for: editor)
        defer { window.close() }
        let ids = session.identities.pageIDs
        let first = PageAnchor(pageID: ids[0], point: CGPoint(x: 11.5, y: 302.25), zoom: 1.25)
        let last = PageAnchor(pageID: ids[2], point: CGPoint(x: 57.5, y: 240.25), zoom: 1.5)
        editor.currentBookmark = { (first, "  Selected passage \n") }
        editor.addFolder(nil)
        let folder = try #require(session.outlineNodes.first)
        #expect(folder.anchor == nil && folder.isOpen)
        let folderEditor = try #require(try nameField(editor).currentEditor() as? NSTextView)
        folderEditor.insertText("  Reading notes  ", replacementRange: NSRange(location: 0, length: folderEditor.string.utf16.count))
        editor.commitEditing()
        #expect(session.outlineNodes.first?.title == "Reading notes")

        editor.addBookmark(nil)
        let firstChild = try #require(session.outlineNodes.first?.children.first)
        #expect(firstChild.title == "Selected passage" && firstChild.anchor == first)
        let field = try nameField(editor)
        let childEditor = try #require(field.currentEditor() as? NSTextView)
        childEditor.insertText("  ", replacementRange: NSRange(location: 0, length: childEditor.string.utf16.count))
        let revision = session.revision
        editor.commitEditing()
        #expect(session.revision == revision && field.stringValue == firstChild.title)
        editor.outline.keyDown(with: try key(36, text: "\r"))
        let renamed = try #require(try nameField(editor).currentEditor() as? NSTextView)
        renamed.insertText("Part one", replacementRange: NSRange(location: 0, length: renamed.string.utf16.count))
        editor.commitEditing()
        #expect(session.outlineNodes.find(firstChild.id)?.title == "Part one")
        editor.currentBookmark = { (last, nil) }
        editor.updateDestination(nil)
        #expect(session.outlineNodes.find(firstChild.id)?.anchor == last)
        editor.addBookmark(nil)
        editor.commitEditing()
        let second = try #require(session.outlineNodes.first?.children.last)
        #expect(second.title == "Page 3" && second.anchor == last)
        #expect(editor.canIndent && editor.canOutdent)
        editor.indentBookmark(nil)
        #expect(session.outlineNodes.find(firstChild.id)?.isOpen == true)
        #expect(session.outlineNodes.find(firstChild.id)?.children.first?.id == second.id)
        #expect(!editor.canIndent && editor.canOutdent)
        editor.outdentBookmark(nil)
        #expect(session.outlineNodes[0].children.map(\.id) == [firstChild.id, second.id])
        editor.outline.keyDown(with: try key(51, text: "\u{7F}"))
        #expect(session.outlineNodes.find(second.id) == nil)
        session.undoManager.undo()
        editor.display(session)
        #expect(session.outlineNodes.find(second.id) == second)
        session.undoManager.redo()
        editor.display(session)
        #expect(session.outlineNodes.find(second.id) == nil)
        #expect(session.lastUndoError == nil)

        try await session.save()
        let reopened = try #require(PDFDocument(url: file))
        let savedFolder = try #require(reopened.outlineRoot?.child(at: 0))
        let savedBookmark = try #require(savedFolder.child(at: 0))
        #expect(savedFolder.label == "Reading notes" && savedFolder.isOpen && savedFolder.destination == nil)
        #expect(savedFolder.numberOfChildren == 1 && savedBookmark.label == "Part one")
        #expect(savedBookmark.destination?.page === reopened.page(at: 2))
        #expect(savedBookmark.destination?.point == last.point && savedBookmark.destination?.zoom == last.zoom)
    }

    @Test func dragReorderAndDisclosureSurviveUndoReloadAndSave() async throws {
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let anchor = PageAnchor(pageID: try #require(session.identities.id(at: 0)), point: CGPoint(x: 10, y: 50))
        let leaf = OutlineNode(title: "Leaf", anchor: anchor)
        let branch = OutlineNode(title: "Branch", anchor: anchor, isOpen: true, children: [leaf])
        let folder = OutlineNode(title: "Closed", children: [OutlineNode(title: "Existing", anchor: anchor)])
        let end = OutlineNode(title: "End", anchor: anchor)
        try session.apply(.replaceOutline(before: [], after: [branch, folder, end]))
        let editor = BookmarkSidebarViewController()
        editor.display(session)
        let window = window(for: editor)
        defer { window.close() }
        let outline = editor.outline
        #expect(outline.numberOfRows == 4)
        let item = try #require(outline.item(atRow: 0))
        let token = try #require(editor.outlineView(outline, pasteboardWriterForItem: item) as? NSPasteboardItem)
        #expect(token.string(forType: .init("dev.litepdf.outline-node-id")) == branch.id.uuidString)
        let revision = session.revision
        #expect(!editor.moveBookmark(branch.id, under: branch.id, proposedIndex: NSOutlineViewDropOnItemIndex))
        #expect(!editor.moveBookmark(branch.id, under: leaf.id, proposedIndex: 0))
        #expect(!editor.moveBookmark(branch.id, under: folder.id, proposedIndex: 3))
        #expect(session.revision == revision)

        #expect(editor.moveBookmark(branch.id, under: nil, proposedIndex: 3))
        #expect(session.outlineNodes.map(\.id) == [folder.id, end.id, branch.id])
        #expect(editor.moveBookmark(branch.id, under: folder.id, proposedIndex: NSOutlineViewDropOnItemIndex))
        #expect(session.outlineNodes[0].isOpen && session.outlineNodes[0].children.last == branch)
        #expect(editor.selectedID == branch.id && outline.numberOfRows == 5)
        let parent = try #require(outline.item(atRow: 0))
        outline.collapseItem(parent)
        #expect(!session.outlineNodes[0].isOpen && session.outlineNodes.find(branch.id)?.isOpen == true)
        #expect(outline.numberOfRows == 2)
        session.undoManager.undo()
        editor.display(session)
        #expect(session.outlineNodes[0].isOpen && outline.numberOfRows == 5)
        session.undoManager.redo()
        editor.display(session)
        #expect(!session.outlineNodes[0].isOpen && outline.numberOfRows == 2)
        try await session.save()
        let reopened = try #require(PDFDocument(url: file))
        let savedFolder = try #require(reopened.outlineRoot?.child(at: 0))
        #expect(!savedFolder.isOpen && savedFolder.numberOfChildren == 2)
        #expect(savedFolder.child(at: 1)?.isOpen == true && savedFolder.child(at: 1)?.child(at: 0)?.label == "Leaf")
    }

    @Test func visibleBookmarkPointUsesScrolledPageCoordinates() async {
        // A windowless PDFView can enqueue a GPU tile with no backing surface. Complete the
        // synchronous navigation assertions before handing control back to AppKit's display loop.
        await #expect(processExitsWith: .success) { @MainActor in
            try BookmarkEditorTests().checkScrolledDestination()
            exit(EXIT_SUCCESS)
        }
    }

    private func checkScrolledDestination() throws {
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let view = InteractivePDFView(frame: CGRect(x: 0, y: 0, width: 210, height: 200))
        view.isHidden = true
        view.document = session.document
        defer { view.document = nil }
        view.autoScales = false
        view.scaleFactor = 1.5
        let page = try #require(session.document.page(at: 1))
        view.go(to: PDFDestination(page: page, at: CGPoint(x: 35, y: 300)))
        let location = try #require(view.bookmarkLocation(in: session))
        try #require(location.anchor.pageID == session.identities.id(at: 1))
        try #require(location.anchor.zoom == view.scaleFactor)
        let point = try #require(location.anchor.point)
        let clipped = view.convert(page.bounds(for: .cropBox), from: page).intersection(view.bounds)
        let visual = view.convert(point, from: page)
        try #require(abs(visual.y - (view.isFlipped ? clipped.minY : clipped.maxY)) < 1)
        try #require(abs(visual.x - clipped.minX) < 1)
    }
}
