import AppKit
import CoreGraphics
import CoreText
import DocumentStore
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing
@testable import LitePDF

@MainActor @Suite struct EraserAndMarkupPolishTests {
    private func makeTextPDF() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-polish-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 420, height: 300)
        let ctx = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 16, nil)
        let attrs: [NSAttributedString.Key: Any] = [kCTFontAttributeName as NSAttributedString.Key: font]
        let lines = [
            "想问题、办事情都要以具体的事实为依据",
            "Second line English and Chinese text sample"
        ]
        for (i, text) in lines.enumerated() {
            ctx.textPosition = CGPoint(x: 40, y: 200 - CGFloat(i) * 52)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs)), ctx)
        }
        ctx.endPDFPage()
        ctx.closePDF()
        return url
    }

    /// Counts non-gray chromatic pixels outside the allowed annotation bounding rectangles.
    /// A floating yellow PDFKit speech-bubble icon (💬) produces hundreds of saturated yellow pixels outside the markup quads.
    private func chromaticPixelsOutside(_ allowed: [CGRect], on page: PDFPage) throws -> Int {
        let bounds = page.bounds(for: .cropBox)
        let w = Int(bounds.width), h = Int(bounds.height)
        let ctx = try #require(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        page.draw(with: .cropBox, to: ctx)
        let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        let padded = allowed.map { $0.insetBy(dx: -3, dy: -3) }
        var stray = 0
        for row in 0..<h {
            let pdfY = CGFloat(h - 1 - row)
            for col in 0..<w {
                let pt = CGPoint(x: CGFloat(col), y: pdfY)
                if padded.contains(where: { $0.contains(pt) }) { continue }
                let idx = (row * w + col) * 4
                let r = Int(data[idx]), g = Int(data[idx + 1]), b = Int(data[idx + 2])
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                if chroma > 30 { stray += 1 }
            }
        }
        return stray
    }

    @Test func highlightAndUnderlineProduceZeroFloatingNoteBubblePixelsBeforeAndAfterSave() async throws {
        _ = NSApplication.shared
        let url = try makeTextPDF()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DocumentSession(url: url)
        let canvas = InteractivePDFView(frame: .zero)
        canvas.changeZoom(0)
        canvas.display(session)
        let pageID = session.identities.pageIDs[0]
        let page = try #require(session.identities.page(for: pageID))
        let body = try #require(page.string) as NSString
        let range1 = body.range(of: "想问题、办事情")
        let range2 = body.range(of: "Second line")
        try #require(range1.location != NSNotFound && range2.location != NSNotFound)

        canvas.annotationColor = .yellow
        canvas.setCurrentSelection(page.selection(for: range1), animate: false)
        canvas.applyMarkup(.underline)
        canvas.setCurrentSelection(page.selection(for: range2), animate: false)
        canvas.applyMarkup(.highlight)

        let records = try #require(session.annotationsByPage[pageID])
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.contents.isEmpty })
        let allowed = records.map(\.bounds)
        #expect(try chromaticPixelsOutside(allowed, on: page) == 0)

        try await session.save()
        let reopened = try DocumentSession(url: url)
        let reopenedPage = try #require(reopened.document.page(at: 0))
        #expect(try chromaticPixelsOutside(allowed, on: reopenedPage) == 0)
        #expect(MarkupExcerpt.text(for: records[0], on: reopenedPage).contains("想问题"))
    }

    @Test func legacyMarkupWithExcerptInContentsMigratesCleanlyWhileRealUserNoteStays() async throws {
        _ = NSApplication.shared
        let url = try makeTextPDF()
        defer { try? FileManager.default.removeItem(at: url) }
        let doc = try #require(PDFDocument(url: url))
        let page = try #require(doc.page(at: 0))
        let body = try #require(page.string) as NSString
        let r1 = body.range(of: "想问题、办事情")
        let r2 = body.range(of: "Second line")
        let sel1 = try #require(page.selection(for: r1))
        let sel2 = try #require(page.selection(for: r2))

        // Legacy markup with mirrored excerpt in /Contents
        let b1 = sel1.bounds(for: page)
        let legacy = PDFAnnotation(bounds: b1, forType: .underline, withProperties: nil)
        legacy.color = .systemYellow
        legacy.contents = sel1.string
        legacy.quadrilateralPoints = PDFAnnotationCodec.localQuadPoints(for: [b1], relativeTo: b1).flatMap { $0.map(NSValue.init(point:)) }
        page.addAnnotation(legacy)

        // Genuine user comment on highlight must NOT be cleared
        let b2 = sel2.bounds(for: page)
        let commented = PDFAnnotation(bounds: b2, forType: .highlight, withProperties: nil)
        commented.color = .systemYellow.withAlphaComponent(0.4)
        commented.contents = "Important review comment"
        commented.quadrilateralPoints = PDFAnnotationCodec.localQuadPoints(for: [b2], relativeTo: b2).flatMap { $0.map(NSValue.init(point:)) }
        page.addAnnotation(commented)
        try #require(doc.write(to: url))

        let session = try DocumentSession(url: url)
        let records = try #require(session.annotationsByPage[session.identities.pageIDs[0]])
        #expect(records.count == 2)
        #expect(records.first(where: { $0.kind == .underline })?.contents.isEmpty == true)
        #expect(records.first(where: { $0.kind == .highlight })?.contents == "Important review comment")
        try await session.save()
    }

    @Test func objectEraserSweepsAtomicallyAndCancelRestoresNativeVisibility() throws {
        _ = NSApplication.shared
        let url = try makeTextPDF()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DocumentSession(url: url)
        let canvas = InteractivePDFView(frame: .zero)
        canvas.changeZoom(0)
        canvas.display(session)
        let pageID = session.identities.pageIDs[0]
        let page = try #require(session.identities.page(for: pageID))

        let note1 = AnnotationRecord(pageID: pageID, kind: .stickyNote,
                                     bounds: CGRect(x: 60, y: 80, width: 24, height: 24),
                                     color: AnnotationColor.yellow.color(for: .stickyNote), contents: "N1")
        let note2 = AnnotationRecord(pageID: pageID, kind: .stickyNote,
                                     bounds: CGRect(x: 150, y: 80, width: 24, height: 24),
                                     color: AnnotationColor.blue.color(for: .stickyNote), contents: "N2")
        try session.apply(.addAnnotation(note1))
        try session.apply(.addAnnotation(note2))
        let revBefore = session.revision

        // Start eraser swipe, then cancel mid-drag with Esc: revision must stay unchanged and native annotations visible.
        canvas.tool = .eraser
        canvas.eraserMode = .object
        #expect(canvas.beginGesture(at: CGPoint(x: 72, y: 92), on: page))
        canvas.updateGesture(at: CGPoint(x: 162, y: 92), on: page)
        #expect(session.revision == revBefore)
        canvas.cancelOperation(nil)
        #expect(session.revision == revBefore)
        #expect(PDFAnnotationCodec.nativeAnnotation(id: note1.id, on: page)?.shouldDisplay == true)
        #expect(PDFAnnotationCodec.nativeAnnotation(id: note2.id, on: page)?.shouldDisplay == true)

        // Complete eraser sweep: both notes removed in ONE atomic undo group.
        canvas.tool = .eraser
        #expect(canvas.beginGesture(at: CGPoint(x: 72, y: 92), on: page))
        canvas.updateGesture(at: CGPoint(x: 162, y: 92), on: page)
        canvas.finishGesture(at: CGPoint(x: 162, y: 92), on: page)
        #expect(session.annotationsByPage[pageID, default: []].isEmpty)

        session.undoManager.undo()
        #expect(session.annotationsByPage[pageID]?.count == 2)
    }

    @Test func partialInkEraserSplitsStrokePreservesIDAndSavesCleanly() async throws {
        _ = NSApplication.shared
        let url = try makeTextPDF()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DocumentSession(url: url)
        let canvas = InteractivePDFView(frame: .zero)
        canvas.changeZoom(0)
        canvas.display(session)
        let pageID = session.identities.pageIDs[0]
        let page = try #require(session.identities.page(for: pageID))

        // Draw a long horizontal ink stroke from x=40..240 at y=120.
        canvas.tool = .ink
        canvas.strokeWidth = 3
        #expect(canvas.beginGesture(at: CGPoint(x: 40, y: 120), on: page))
        canvas.updateGesture(at: CGPoint(x: 140, y: 120), on: page)
        canvas.finishGesture(at: CGPoint(x: 240, y: 120), on: page)
        let ink = try #require(session.annotationsByPage[pageID]?.first)
        #expect(ink.kind == .ink && ink.inkPaths?.count == 1 && ink.lineWidth == 3)

        // Sweep Partial Eraser vertically across the middle (x=140).
        canvas.tool = .eraser
        canvas.eraserMode = .partial
        canvas.eraserSize = .medium
        #expect(canvas.beginGesture(at: CGPoint(x: 140, y: 90), on: page))
        canvas.updateGesture(at: CGPoint(x: 140, y: 150), on: page)
        canvas.finishGesture(at: CGPoint(x: 140, y: 150), on: page)

        let split = try #require(session.annotationsByPage[pageID]?.first)
        #expect(split.id == ink.id)
        #expect(split.inkPaths?.count == 2)

        session.undoManager.undo()
        #expect(session.annotationsByPage[pageID]?.first?.inkPaths?.count == 1)
        session.undoManager.redo()
        #expect(session.annotationsByPage[pageID]?.first?.inkPaths?.count == 2)

        try await session.save()
        let reopened = try DocumentSession(url: url)
        let saved = try #require(reopened.annotationsByPage[reopened.identities.pageIDs[0]]?.first)
        #expect(saved.id == ink.id && saved.inkPaths?.count == 2)
    }
}
