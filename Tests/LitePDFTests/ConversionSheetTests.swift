import AppKit
import Conversion
import CoreText
import DocumentStore
import PDFKit
import ReaderCore
import Testing
@testable import LitePDF

@MainActor struct ConversionSheetTests {
    private func fixture() throws -> (session: DocumentSession, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-export-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Reader Notes.pdf")
        var box = CGRect(x: 0, y: 0, width: 260, height: 320)
        let context = try #require(CGContext(file as CFURL, mediaBox: &box, nil))
        for word in ["First", "Second", "Third"] {
            context.beginPDFPage(nil)
            let line = NSAttributedString(string: "\(word) chapter", attributes: [.font: NSFont.systemFont(ofSize: 15)])
            context.textPosition = CGPoint(x: 20, y: 270)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
        }
        context.closePDF()
        return (try DocumentSession(url: file), folder)
    }

    private func send(_ control: NSControl) throws {
        let action = try #require(control.action)
        try #require(control.sendAction(action, to: control.target))
    }

    private func fitsInSheet(_ controls: [NSView], _ sheet: ConversionSheetController) throws {
        let content = try #require(sheet.window?.contentView)
        content.layoutSubtreeIfNeeded()
        for control in controls {
            let frame = control.convert(control.bounds, to: content)
            #expect(!frame.isEmpty && content.bounds.contains(frame))
        }
    }

    @Test func validatesRangeAndShowsOnlyApplicableImageOptions() throws {
        _ = NSApplication.shared
        let (session, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = ConversionSheetController(session: session, currentPageIndex: 1)
        #expect(sheet.formatPicker.itemTitles == ["PNG Images", "JPEG Images", "Plain Text (.txt)",
                                                     "Markdown (.md)", "HTML (.html)", "Word Document (.docx)"])
        #expect(sheet.rangeMessage.stringValue == "3 pages" && sheet.exportButton.isEnabled)
        #expect(sheet.rangeField.isHidden && !sheet.dpiPicker.isHiddenOrHasHiddenAncestor)
        #expect(sheet.qualitySlider.isHiddenOrHasHiddenAncestor)
        #expect(sheet.dpiPicker.itemArray.map(\.tag) == [72, 144, 200, 300])
        sheet.formatPicker.selectItem(withTitle: "JPEG Images")
        try send(sheet.formatPicker)
        #expect(!sheet.qualitySlider.isHiddenOrHasHiddenAncestor && sheet.qualitySlider.doubleValue == 85)
        try fitsInSheet([sheet.formatPicker, sheet.rangePicker, sheet.dpiPicker, sheet.qualitySlider,
                         sheet.cancelButton, sheet.exportButton], sheet)
        sheet.formatPicker.selectItem(withTitle: "Plain Text (.txt)")
        try send(sheet.formatPicker)
        #expect(sheet.dpiPicker.isHiddenOrHasHiddenAncestor && sheet.qualitySlider.isHiddenOrHasHiddenAncestor)

        sheet.rangePicker.selectedSegment = 1
        try send(sheet.rangePicker)
        #expect(sheet.rangeMessage.stringValue == "1 page" && sheet.rangeField.isHidden)
        sheet.rangePicker.selectedSegment = 2
        try send(sheet.rangePicker)
        #expect(!sheet.rangeField.isHidden)
        let changed = Notification(name: NSControl.textDidChangeNotification, object: sheet.rangeField)
        sheet.rangeField.stringValue = "3-4"
        sheet.rangeField.delegate?.controlTextDidChange?(changed)
        #expect(!sheet.exportButton.isEnabled && sheet.rangeMessage.stringValue.contains("Page 4"))
        #expect(sheet.startExport(to: folder.appendingPathComponent("invalid.txt")) == nil)
        sheet.rangeField.stringValue = "2-3, 2"
        sheet.rangeField.delegate?.controlTextDidChange?(changed)
        #expect(sheet.exportButton.isEnabled && sheet.rangeMessage.stringValue == "2 pages")
    }

    @Test func fileMenuOpensSheetAndExportsCurrentEdits() async throws {
        let app = NSApplication.shared
        let delegate = AppDelegate(arguments: [])
        delegate.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification, object: app))
        let file = try #require(app.mainMenu?.item(withTitle: "File")?.submenu)
        let export = try #require(file.item(withTitle: "Export…"))
        let printItem = try #require(file.item(withTitle: "Print…"))
        let images = try #require(file.item(withTitle: "Create PDF from Images…"))
        #expect(export.keyEquivalent == "e" && export.keyEquivalentModifierMask == .command)
        #expect(printItem.keyEquivalent == "p" && printItem.keyEquivalentModifierMask == .command)
        #expect(images.keyEquivalent == "i" && images.keyEquivalentModifierMask == [.command, .shift])
        #expect(images.target as? AppDelegate === delegate)
        let page = try #require(app.mainMenu?.item(withTitle: "Page")?.submenu)
        let right = try #require(page.item(withTitle: "Rotate Right"))
        let left = try #require(page.item(withTitle: "Rotate Left"))
        #expect(right.keyEquivalent == "r" && right.keyEquivalentModifierMask == .command)
        #expect(left.keyEquivalent == "r" && left.keyEquivalentModifierMask == [.command, .shift])
        var keys = Set<String>()
        for submenu in (app.mainMenu?.items ?? []).compactMap(\.submenu) {
            for item in submenu.items where !item.keyEquivalent.isEmpty {
                let key = "\(item.keyEquivalentModifierMask.rawValue)/\(item.keyEquivalent)"
                #expect(keys.insert(key).inserted)
            }
        }

        let (session, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let reader = ReaderWindowController()
        let window = try #require(reader.window)
        // Avoid scheduling GPU tiles on test machines without a display server.
        reader.pdf.removeFromSuperview()
        reader.pdf.frame = .zero
        let toolbar = try #require(window.toolbar)
        let item = try #require(reader.toolbar(toolbar, itemForItemIdentifier: .init("reader.export"),
                                             willBeInsertedIntoToolbar: true))
        #expect(item.label == "Export" && item.action == export.action)
        #expect(!reader.validateToolbarItem(item) && !reader.validateMenuItem(printItem))
        let ids = session.identities.pageIDs
        try session.apply(.reorderPages(before: ids, after: [ids[2], ids[0], ids[1]]))
        reader.display(session)
        #expect(reader.validateToolbarItem(item) && reader.validateMenuItem(printItem))
        try #require(window.tryToPerform(try #require(export.action), with: export))
        let sheet = try #require(reader.conversionSheet)
        #expect(sheet.window?.sheetParent === window)
        defer { if let panel = sheet.window { window.endSheet(panel) } }
        sheet.formatPicker.selectItem(withTitle: "HTML (.html)")
        try send(sheet.formatPicker)
        sheet.rangePicker.selectedSegment = 2
        try send(sheet.rangePicker)
        sheet.rangeField.stringValue = "1,3"
        let destination = folder.appendingPathComponent("selected.html")
        let job = try #require(sheet.startExport(to: destination))
        #expect(sheet.isExporting && !sheet.progress.isHidden && !sheet.formatPicker.isEnabled)
        await job.value
        #expect(sheet.result?.outputURLs == [destination] && sheet.result?.exportedPages == 2)
        #expect(!sheet.isExporting && !sheet.revealButton.isHidden && sheet.cancelButton.title == "Done")
        #expect(sheet.status.stringValue.contains("Exported 2 pages"))
        try fitsInSheet([sheet.status, sheet.revealButton, sheet.cancelButton], sheet)
        let html = try String(contentsOf: destination, encoding: .utf8)
        let third = try #require(html.range(of: "Third chapter"))
        let second = try #require(html.range(of: "Second chapter"))
        #expect(third.lowerBound < second.lowerBound && !html.contains("First chapter"))
        #expect(session.isDirty)
    }

    @Test func cancelReturnsToOptionsAndCurrentPageCanBeRetried() async throws {
        _ = NSApplication.shared
        let (session, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = ConversionSheetController(session: session, currentPageIndex: 1)
        sheet.formatPicker.selectItem(withTitle: "Plain Text (.txt)")
        try send(sheet.formatPicker)
        sheet.rangePicker.selectedSegment = 1
        try send(sheet.rangePicker)
        let destination = folder.appendingPathComponent("current.txt")
        let first = try #require(sheet.startExport(to: destination))
        try send(sheet.cancelButton)
        await first.value
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!sheet.isExporting && sheet.result == nil && sheet.exportButton.isEnabled)
        #expect(sheet.status.stringValue == "Export canceled.")
        let retry = try #require(sheet.startExport(to: destination))
        await retry.value
        let output = try String(contentsOf: destination, encoding: .utf8)
        #expect(output.contains("Second chapter") && !output.contains("First chapter") && !output.contains("Third chapter"))
        #expect(sheet.result?.exportedPages == 1)
    }
}
