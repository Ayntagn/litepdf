import AppKit
import CoreText
import DocumentStore
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing
@testable import LitePDF

@MainActor struct CanvasAnnotationTests {
    private func fixture() throws -> (DocumentSession, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-canvas-\(UUID()).pdf")
        var paper = CGRect(x: 0, y: 0, width: 400, height: 560)
        let context = try #require(CGContext(file as CFURL, mediaBox: &paper, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 13, nil)
        for index in 1...2 {
            context.beginPDFPage(nil)
            for (i, text) in ["Page \(index) first line", "Second selection line"].enumerated() {
                let line = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
                context.textPosition = CGPoint(x: 40, y: 505 - 26 * i)
                CTLineDraw(CTLineCreateWithAttributedString(line), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return (try DocumentSession(url: file), file)
    }

    private func canvas(for session: DocumentSession) -> InteractivePDFView {
        let view = InteractivePDFView(frame: .zero)
        view.changeZoom(0)
        view.display(session)
        return view
    }

    private func key(_ code: UInt16, _ text: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                      isARepeat: false, keyCode: code))
    }

    @Test func allTenToolsRoundTripWithGroupedMultilineMarkupAndInspectorEdits() async throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let canvas = canvas(for: session)
        let ids = session.identities.pageIDs
        let page = try #require(session.identities.page(for: ids[0]))
        let all = try #require(session.document.selectionForEntireDocument)
        let groups = PDFSelectionHelper.geometry(for: all, identities: session.identities)
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { $0.lineBounds.count == 2 })
        for kind in [AnnotationKind.highlight, .underline, .strikeOut] {
            canvas.setCurrentSelection(all, animate: false)
            canvas.applyMarkup(kind)
            #expect(canvas.currentSelection?.string?.isEmpty != false)
            for group in groups {
                let record = try #require(session.annotationsByPage[group.pageID]?.last)
                let targetPage = try #require(session.identities.page(for: group.pageID))
                #expect(record.kind == kind)
                #expect(record.bounds == group.bounds)
                if kind == .underline {
                    #expect(record.quadPoints?.count == group.quadPoints.count)
                } else {
                    #expect(record.quadPoints == group.quadPoints)
                }
                #expect(record.contents.isEmpty)
                #expect(MarkupExcerpt.text(for: record, on: targetPage).contains("Second selection line"))
            }
            session.undoManager.undo()
            #expect(ids.allSatisfy { session.annotationsByPage[$0]?.contains { $0.kind == kind } != true })
            session.undoManager.redo()
            #expect(ids.allSatisfy { session.annotationsByPage[$0]?.last?.kind == kind })
        }

        for (index, tool) in [AnnotationTool.stickyNote, .freeText, .rectangle, .ellipse, .line, .arrow, .ink].enumerated() {
            canvas.tool = tool
            canvas.annotationColor = AnnotationColor.allCases[index]
            let start = CGPoint(x: 36, y: 425 - index * 58), end = CGPoint(x: 123, y: start.y - 31)
            #expect(canvas.beginGesture(at: start, on: page))
            if tool == .ink {
                canvas.updateGesture(at: CGPoint(x: 68, y: start.y + 12), on: page)
                canvas.updateGesture(at: CGPoint(x: 92, y: start.y - 18), on: page)
            }
            canvas.finishGesture(at: tool == .stickyNote || tool == .freeText ? start : end, on: page)
            let record = try #require(session.annotationsByPage[ids[0]]?.last)
            #expect(canvas.selectedAnnotationID == record.id && record.kind == tool.kind)
            if tool == .stickyNote { #expect(record.bounds.size == CGSize(width: 24, height: 24)) }
            if tool == .freeText { #expect(record.bounds.size == CGSize(width: 180, height: 44)) }
            if tool == .rectangle || tool == .ellipse {
                #expect(record.bounds == CGRect(x: start.x, y: end.y, width: 87, height: 31))
            }
            if tool == .line || tool == .arrow {
                let points = try #require(record.linePoints)
                #expect(points.0 == CGPoint(x: start.x - record.bounds.minX, y: start.y - record.bounds.minY))
                #expect(points.1 == CGPoint(x: end.x - record.bounds.minX, y: end.y - record.bounds.minY))
            }
            if tool == .ink {
                let stroke = try #require(record.inkPaths?.first)
                #expect(stroke.count > 4)
                #expect(stroke.first == CGPoint(x: start.x - record.bounds.minX, y: start.y - record.bounds.minY))
                #expect(stroke.last == CGPoint(x: end.x - record.bounds.minX, y: end.y - record.bounds.minY))
            }
            let editor = AnnotationEditorViewController(session: session, record: record)
            _ = editor.view
            editor.contents.string = "/note \(tool.title)"
            editor.commitContents()
            editor.chooseColor(.purple)
            if tool == .freeText { editor.setSize(18) }
            else if tool != .stickyNote { editor.setSize(3) }
        }
        #expect(Set(session.annotationsByPage[ids[0], default: []].map(\.kind)) == Set(AnnotationKind.allCases))
        #expect(session.makeSaveSnapshot().needsStructuralWrite)
        try await session.save()
        let reopened = try DocumentSession(url: file)
        for (index, originalPage) in ids.enumerated() {
            let actual = reopened.annotationsByPage[reopened.identities.pageIDs[index], default: []]
            let expected = session.annotationsByPage[originalPage, default: []]
            #expect(actual.map(\.id) == expected.map(\.id))
            for (stored, source) in zip(actual, expected) {
                #expect(stored.kind == source.kind)
                #expect(stored.contents == source.contents && stored.color.isClose(to: source.color))
                #expect(abs(stored.bounds.minX - source.bounds.minX) < 0.01)
                #expect(abs(stored.bounds.height - source.bounds.height) < 0.01)
                if source.kind == .freeText { #expect(stored.fontSize == 18) }
                if [.rectangle, .ellipse, .line, .arrow, .ink].contains(source.kind) { #expect(stored.lineWidth == 3) }
            }
        }
    }

    @Test func moveResizeEscapeAndDeleteProduceOneUndoStepPerGesture() async throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let canvas = canvas(for: session)
        let id = session.identities.pageIDs[0], page = try #require(session.document.page(at: 0))
        let start = CGPoint(x: 70, y: 75), end = CGPoint(x: 190, y: 145)
        canvas.tool = .rectangle
        #expect(canvas.beginGesture(at: start, on: page))
        canvas.finishGesture(at: end, on: page)
        let original = try #require(session.annotationsByPage[id]?.first)
        canvas.tool = .select
        let center = CGPoint(x: 110, y: 100), shifted = CGPoint(x: 131, y: 114)
        #expect(canvas.beginGesture(at: center, on: page))
        let revision = session.revision
        for i in 1...20 { canvas.updateGesture(at: CGPoint(x: center.x + CGFloat(i), y: center.y + 10), on: page) }
        #expect(session.revision == revision)
        canvas.finishGesture(at: shifted, on: page)
        let moved = try #require(session.annotationsByPage[id]?.first)
        #expect(moved.bounds == original.bounds.offsetBy(dx: 21, dy: 14))
        #expect(session.revision == revision + 1)
        session.undoManager.undo()
        #expect(session.annotationsByPage[id]?.first == original)
        session.undoManager.redo()
        #expect(session.annotationsByPage[id]?.first == moved)

        let corner = CGPoint(x: moved.bounds.maxX, y: moved.bounds.maxY)
        #expect(canvas.beginGesture(at: corner, on: page))
        canvas.finishGesture(at: CGPoint(x: corner.x + 28, y: corner.y + 30), on: page)
        let resized = try #require(session.annotationsByPage[id]?.first)
        #expect(resized.bounds.origin == moved.bounds.origin)
        #expect(resized.bounds.size == CGSize(width: moved.bounds.width + 28, height: moved.bounds.height + 30))
        try await session.save()
        let saved = try DocumentSession(url: file)
        #expect(saved.annotationsByPage[saved.identities.pageIDs[0]]?.first?.bounds == resized.bounds)

        let afterResize = session.revision
        #expect(canvas.beginGesture(at: shifted, on: page))
        canvas.updateGesture(at: CGPoint(x: shifted.x + 10, y: shifted.y + 4), on: page)
        let native = try #require(PDFAnnotationCodec.nativeAnnotation(id: original.id, on: page))
        #expect(!native.shouldDisplay)
        canvas.keyDown(with: try key(53, "\u{1b}"))
        #expect(native.shouldDisplay && canvas.tool == .select && canvas.selectedAnnotationID == nil)
        #expect(session.revision == afterResize && session.annotationsByPage[id]?.first == resized)
        canvas.selectAnnotation(original.id)
        canvas.keyDown(with: try key(51, "\u{7f}"))
        #expect(canvas.selectedAnnotationID == nil && session.annotationsByPage[id]?.isEmpty == true)
        session.undoManager.undo()
        #expect(session.annotationsByPage[id]?.first == resized)
        session.undoManager.redo()
        try await session.save()
        #expect(PDFDocument(url: file)?.page(at: 0)?.annotations.isEmpty == true)
    }

    @Test func endpointAndInkResizingPreserveLocalGeometryAndTextGaps() async throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let canvas = canvas(for: session)
        let id = session.identities.pageIDs[0], page = try #require(session.document.page(at: 0))
        let a = CGPoint(x: 230, y: 190), b = CGPoint(x: 90, y: 80), c = CGPoint(x: 205, y: 230)
        canvas.tool = .arrow
        #expect(canvas.beginGesture(at: a, on: page))
        canvas.finishGesture(at: b, on: page)
        canvas.tool = .select
        #expect(canvas.beginGesture(at: a, on: page))
        canvas.finishGesture(at: c, on: page)
        let arrow = try #require(session.annotationsByPage[id]?.last)
        #expect(AnnotationHandle.start.position(in: arrow) == c)
        #expect(AnnotationHandle.end.position(in: arrow) == b)
        // The empty half of the diagonal line's bounding box remains available for native text selection.
        #expect(!canvas.beginGesture(at: CGPoint(x: 195, y: 85), on: page))
        #expect(canvas.selectedAnnotationID == nil)

        canvas.tool = .ink
        #expect(canvas.beginGesture(at: CGPoint(x: 70, y: 320), on: page))
        canvas.updateGesture(at: CGPoint(x: 110, y: 345), on: page)
        canvas.finishGesture(at: CGPoint(x: 140, y: 305), on: page)
        let ink = try #require(session.annotationsByPage[id]?.last)
        canvas.tool = .select
        let h = try #require(AnnotationHandle.topRight.position(in: ink))
        #expect(canvas.beginGesture(at: h, on: page))
        canvas.finishGesture(at: CGPoint(x: h.x + ink.bounds.width, y: h.y), on: page)
        let enlarged = try #require(session.annotationsByPage[id]?.last)
        let before = try #require(ink.inkPaths?.first), after = try #require(enlarged.inkPaths?.first)
        #expect(zip(before, after).allSatisfy { abs($1.x - 2 * $0.x) < 0.01 && abs($0.y - $1.y) < 0.01 })
        try await session.save()
        let reopened = try DocumentSession(url: file)
        let saved = reopened.annotationsByPage[reopened.identities.pageIDs[0], default: []]
        let savedArrow = try #require(saved.first { $0.id == arrow.id })
        #expect(AnnotationHandle.start.position(in: savedArrow) == c)
        #expect(AnnotationHandle.end.position(in: savedArrow) == b)
        let vertices = try #require(saved.first { $0.id == ink.id }?.inkPaths?.first)
        #expect(vertices.count == after.count && zip(vertices, after).allSatisfy { $0.distance(to: $1) < 0.01 })
    }
}

extension CanvasAnnotationTests {
    @Test func nativeDocumentViewRoutesDrawAndTextDragIntoCanvasTools() throws {
        let (session, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let canvas = canvas(for: session)
        let page = try #require(session.document.page(at: 0))
        let id = session.identities.pageIDs[0]
        let native = try #require(canvas.documentView)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        defer { window.close() }

        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            let location = canvas.convert(canvas.convert(point, from: page), to: nil)
            return try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let a = CGPoint(x: 50, y: 60), b = CGPoint(x: 190, y: 155)
        canvas.tool = .ellipse
        native.mouseDown(with: try event(.leftMouseDown, at: a))
        native.mouseDragged(with: try event(.leftMouseDragged, at: b))
        #expect(session.revision == 0)
        native.mouseUp(with: try event(.leftMouseUp, at: b))
        let ellipse = try #require(session.annotationsByPage[id]?.first)
        #expect(ellipse.kind == .ellipse && ellipse.bounds == CGRect(x: 50, y: 60, width: 140, height: 95))

        let body = try #require(page.string) as NSString
        let first = try #require(page.selection(for: body.range(of: "Page")))
        let last = try #require(page.selection(for: body.range(of: "selection line")))
        let lhs = first.bounds(for: page), rhs = last.bounds(for: page)
        let start = CGPoint(x: lhs.minX + 1, y: lhs.midY), end = CGPoint(x: rhs.maxX - 1, y: rhs.midY)
        canvas.tool = .underline
        native.mouseDown(with: try event(.leftMouseDown, at: start))
        native.mouseDragged(with: try event(.leftMouseDragged, at: end))
        #expect(canvas.currentSelection?.selectionsByLine().count == 2)
        let menu = try #require(canvas.menu(for: event(.rightMouseDown, at: start)))
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == [
            "Copy", "Highlight", "Underline", "Strikethrough", "Add Sticky Note", "Add Bookmark from Selection"
        ])
        native.mouseUp(with: try event(.leftMouseUp, at: end))
        let underline = try #require(session.annotationsByPage[id]?.last)
        #expect(underline.kind == .underline && underline.quadPoints?.count == 2)
        #expect(canvas.currentSelection?.string?.isEmpty != false && session.revision == 2)

        canvas.tool = .arrow
        native.mouseDown(with: try event(.leftMouseDown, at: a))
        native.mouseDragged(with: try event(.leftMouseDragged, at: b))
        canvas.keyDown(with: try key(53, "\u{1b}"))
        native.mouseDragged(with: try event(.leftMouseDragged, at: b))
        native.mouseUp(with: try event(.leftMouseUp, at: b))
        #expect(canvas.tool == .select && canvas.selectedAnnotationID == nil && session.revision == 2)
    }
}

extension CanvasAnnotationTests {
    @Test func importedRepeatedNamesRemainIndependentAcrossTableCanvasEditsAndDeletion() async throws {
        let (base, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: file) }
        for (index, page) in base.identities.pageIDs.enumerated() {
            try base.apply(.addAnnotation(AnnotationRecord(id: "shared-name", pageID: page, kind: .stickyNote,
                bounds: CGRect(x: 40, y: 75, width: 24, height: 24), color: AnnotationColor.yellow.color(for: .stickyNote),
                contents: "Page \(index + 1)")))
        }
        try await base.save()
        let session = try DocumentSession(url: file)
        let pages = session.identities.pageIDs
        let canvas = canvas(for: session)
        canvas.setMode(.singlePage)
        let inspector = AnnotationSidebarViewController()
        inspector.connect(to: canvas)
        inspector.display(session)
        _ = inspector.view
        inspector.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        inspector.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        #expect(canvas.selectedAnnotation?.pageID == pages[1])
        #expect(canvas.currentPage === session.identities.page(for: pages[1]))
        let second = try #require(inspector.editor)
        #expect(second.record.pageID == pages[1])
        second.contents.string = "/note on page two"
        second.commitContents()
        #expect(session.annotationsByPage[pages[1]]?.first?.contents == "/note on page two")
        #expect(session.annotationsByPage[pages[0]]?.first?.contents == "Page 1")

        let firstPage = try #require(session.identities.page(for: pages[0]))
        #expect(canvas.beginGesture(at: CGPoint(x: 52, y: 87), on: firstPage))
        canvas.finishGesture(at: CGPoint(x: 52, y: 87), on: firstPage)
        #expect(inspector.tableView.selectedRow == 0 && inspector.editor?.record.pageID == pages[0])
        inspector.editor?.deleteAnnotation()
        #expect(canvas.selectedAnnotationID == nil && inspector.editor == nil)
        #expect(session.annotationsByPage[pages[0]]?.isEmpty == true)
        try await session.save()
        let saved = try DocumentSession(url: file)
        let note = try #require(saved.annotationsByPage[saved.identities.pageIDs[1]]?.first)
        #expect(note.id == "shared-name" && note.contents == "/note on page two")
    }
}
