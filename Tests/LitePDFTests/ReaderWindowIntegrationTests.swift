import AppKit
import CoreText
import DocumentStore
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing
@testable import LitePDF

@MainActor struct ReaderWindowIntegrationTests {
    private func document() throws -> (DocumentSession, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-reader-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 360, height: 480)
        let context = try #require(CGContext(file as CFURL, mediaBox: &box, nil))
        for number in 1...2 {
            context.beginPDFPage(nil)
            let line = NSAttributedString(string: "Reading page \(number)", attributes: [.font: NSFont.systemFont(ofSize: 14)])
            context.textPosition = CGPoint(x: 20, y: 330)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
        }
        context.closePDF()
        return (try DocumentSession(url: file), file)
    }

    private func action(_ item: NSMenuItem?, in window: NSWindow) throws {
        let item = try #require(item)
        let selector = try #require(item.action)
        if let target = item.target {
            try #require(NSApplication.shared.sendAction(selector, to: target, from: item))
        } else {
            try #require(window.tryToPerform(selector, with: item))
        }
    }

    private func rightClick(at point: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    @Test func mainMenuAndToolbarDriveTheWindowAndCurrentSelection() async {
        // Exercise a fully sized PDFView synchronously on a machine that may have no display server.
        await #expect(processExitsWith: .success) { @MainActor in
            try ReaderWindowIntegrationTests().checkEditingActions()
            exit(EXIT_SUCCESS)
        }
    }

    private func checkEditingActions() throws {
        let app = NSApplication.shared
        let delegate = AppDelegate(arguments: [])
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification, object: app))
        let bookmarks = try #require(app.mainMenu?.item(withTitle: "Bookmarks")?.submenu)
        let tools = try #require(app.mainMenu?.item(withTitle: "Tools")?.submenu)
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let reader = ReaderWindowController()
        let window = try #require(reader.window)
        let add = try #require(bookmarks.item(withTitle: "Add Bookmark"))
        let addFolder = try #require(bookmarks.item(withTitle: "Add Folder"))
        try #require(add.keyEquivalent == "d" && add.keyEquivalentModifierMask == .command)
        try #require(addFolder.keyEquivalent == "d" && addFolder.keyEquivalentModifierMask == [.command, .shift])
        try #require(!reader.validateMenuItem(add))
        reader.display(session)
        let pdf = reader.pdf
        let page = try #require(session.document.page(at: 1))
        pdf.go(to: page)
        let text = try #require(page.selection(for: NSRange(location: 0, length: 7)))
        pdf.setCurrentSelection(text, animate: false)
        try action(add, in: window)
        let bookmark = try #require(session.outlineNodes.first)
        try #require(bookmark.title == "Reading" && bookmark.anchor?.pageID == session.identities.id(at: 1))
        try #require(bookmark.anchor?.point != nil && reader.sidebar.selectedTab == .bookmarks)
        let treeView = reader.sidebar.bookmarks.outline
        let cell = try #require(treeView.view(atColumn: 0, row: treeView.selectedRow, makeIfNecessary: true) as? NSTableCellView)
        let name = try #require(cell.textField?.currentEditor() as? NSTextView)
        name.insertText("Selected chapter", replacementRange: NSRange(location: 0, length: name.string.utf16.count))
        // A second add while the first name is being edited must finish that edit before reloading rows.
        try action(addFolder, in: window)
        try #require(reader.commitPendingEdits())
        try #require(session.outlineNodes.find(bookmark.id)?.title == "Selected chapter")
        let folder = try #require(session.outlineNodes.last)
        try #require(folder.anchor == nil && folder.isOpen && folder.id != bookmark.id)
        let indent = try #require(bookmarks.item(withTitle: "Indent Bookmark"))
        try #require(reader.validateMenuItem(indent))
        try action(indent, in: window)
        try #require(session.outlineNodes[0].children.first?.id == folder.id)
        try action(bookmarks.item(withTitle: "Outdent Bookmark"), in: window)
        try #require(session.outlineNodes.last?.id == folder.id)

        pdf.go(to: try #require(session.document.page(at: 0)))
        let firstRow = treeView.rect(ofRow: 0)
        let location = treeView.convert(CGPoint(x: firstRow.midX, y: firstRow.midY), to: nil)
        let rowMenu = try #require(treeView.menu(for: try rightClick(at: location)))
        try #require(rowMenu.items.map(\.title) == ["Add Child Bookmark", "Add Child Folder", "Rename",
            "Update Destination to Current View", "Indent", "Outdent", "Delete"])
        try action(rowMenu.item(withTitle: "Update Destination to Current View"), in: window)
        try #require(session.outlineNodes.find(bookmark.id)?.anchor?.pageID == session.identities.id(at: 0))
        try action(rowMenu.item(withTitle: "Add Child Folder"), in: window)
        try #require(reader.commitPendingEdits())
        let nested = try #require(session.outlineNodes.find(bookmark.id)?.children.first)
        pdf.go(to: page)
        pdf.setCurrentSelection(text, animate: false)
        let selectionMenu = try #require(pdf.menu(for: try rightClick(at: .zero)))
        try #require(selectionMenu.items.filter { !$0.isSeparatorItem }.map(\.title) ==
            ["Copy", "Highlight", "Underline", "Strikethrough", "Add Sticky Note", "Add Bookmark from Selection"])
        try action(selectionMenu.item(withTitle: "Add Bookmark from Selection"), in: window)
        try #require(reader.commitPendingEdits())
        let fromSelection = try #require(session.outlineNodes.find(nested.id)?.children.first)
        try #require(fromSelection.title == "Reading" && fromSelection.anchor?.pageID == session.identities.id(at: 1))

        let keys = ["\u{1b}", "h", "u", "k", "n", "t", "r", "e", "l", "a", "i", "x"]
        for (index, tool) in AnnotationTool.allCases.enumerated() {
            let item = try #require(tools.item(withTitle: tool.title))
            try #require(item.keyEquivalent == keys[index] && item.tag == index)
            try #require(item.keyEquivalentModifierMask == (tool == .select ? [] : [.control, .command]))
        }
        let toolbar = try #require(window.toolbar)
        let options = try #require(reader.toolbar(toolbar, itemForItemIdentifier: .init("reader.annotationTool"),
                                                 willBeInsertedIntoToolbar: true) as? NSMenuToolbarItem)
        let colors = try #require(reader.toolbar(toolbar, itemForItemIdentifier: .init("reader.annotationColor"),
                                                willBeInsertedIntoToolbar: true) as? NSMenuToolbarItem)
        try #require(options.menu.items.map(\.title) == AnnotationTool.allCases.map(\.title))
        try #require(colors.menu.items.map(\.title) == AnnotationColor.allCases.map(\.title))
        try action(colors.menu.item(withTitle: "Blue"), in: window)
        try action(options.menu.item(withTitle: "Arrow"), in: window)
        try #require(pdf.annotationColor == .blue && pdf.tool == .arrow)
        pdf.setCurrentSelection(text, animate: false)
        try action(tools.item(withTitle: "Highlight"), in: window)
        let id = session.identities.pageIDs[1]
        let mark = try #require(session.annotationsByPage[id]?.first)
        try #require(mark.kind == .highlight && mark.contents.isEmpty && mark.color == AnnotationColor.blue.color(for: .highlight))
        try #require(MarkupExcerpt.text(for: mark, on: page).contains("Reading"))
        try #require(pdf.currentSelection?.string?.isEmpty != false)
        try action(tools.item(withTitle: "Select"), in: window)
        try #require(pdf.tool == .select && pdf.selectedAnnotationID == nil)
        try action(options.menu.item(withTitle: "Ink"), in: window)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        pdf.keyDown(with: escape)
        try #require(pdf.tool == .select)
        let selection = try #require(tools.item(withTitle: "Underline Selection"))
        try #require(!reader.validateMenuItem(selection))
        pdf.setCurrentSelection(text, animate: false)
        try #require(reader.validateMenuItem(selection))
        try action(selection, in: window)
        try #require(session.annotationsByPage[id]?.last?.kind == .underline)
    }

    @Test func saveCommitsTheActiveRenameAndCloseRecognizesAnInspectorDraft() async throws {
        _ = NSApplication.shared
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let reader = ReaderWindowController()
        let window = try #require(reader.window)
        // Keep PDFKit from scheduling offscreen GPU tiles while the save worker runs.
        reader.pdf.removeFromSuperview()
        reader.pdf.frame = .zero
        reader.display(session)
        let note = AnnotationRecord(pageID: session.identities.pageIDs[0], kind: .stickyNote,
                                    bounds: CGRect(x: 20, y: 200, width: 24, height: 24),
                                    color: AnnotationColor.yellow.color(for: .stickyNote), contents: "Original")
        try session.apply(.addAnnotation(note))
        reader.addBookmarkFolder(nil)
        let outline = reader.sidebar.bookmarks.outline
        let cell = try #require(outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: true) as? NSTableCellView)
        let field = try #require(cell.textField?.currentEditor() as? NSTextView)
        field.insertText("Saved during rename", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        reader.saveDocument(nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while session.isDirty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!session.isDirty)
        let reopened = try #require(PDFDocument(url: file))
        #expect(reopened.outlineRoot?.child(at: 0)?.label == "Saved during rename")
        #expect(await reader.approveClosing())

        let tab = NSMenuItem()
        tab.tag = SidebarTab.annotations.rawValue
        reader.switchSidebar(tab)
        reader.pdf.selectAnnotation(note.id)
        let editor = try #require(reader.sidebar.annotations.editor)
        editor.contents.string = "/draft at close"
        #expect(!session.isDirty)
        #expect(!reader.windowShouldClose(window))
        #expect(session.isDirty && session.annotationsByPage[note.pageID]?.first?.contents == "/draft at close")
        // Restore the saved state before AppKit presents the close-confirmation sheet.
        session.undoManager.undo()
        #expect(!session.isDirty)
    }
}
