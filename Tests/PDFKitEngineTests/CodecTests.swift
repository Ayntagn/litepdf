import AppKit
import CoreText
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing

enum EngineFixture {
    /// A Quartz-generated text fixture, independent of PDFKit's writer.
    static func data(pages: Int) throws -> Data {
        let bytes = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: bytes as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 420, height: 600)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        let font = CTFontCreateWithName("HiraginoSansGB-W3" as CFString, 14, nil)
        for index in 0..<pages {
            context.beginPDFPage(nil)
            for (row, text) in ["Chapter \(index + 1) 中文导航", "Next Latin copy and Latin copy", "End"].enumerated() {
                let string = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
                context.textPosition = CGPoint(x: 36, y: 530 - 32 * row)
                CTLineDraw(CTLineCreateWithAttributedString(string), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return bytes as Data
    }
}

@Suite struct CodecTests {
    @Test func allAnnotationKindsSurviveTwoWritesAndIndependentReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        let first = directory.appendingPathComponent("structural.pdf")
        let second = directory.appendingPathComponent("named.pdf")
        try EngineFixture.data(pages: 1).write(to: source)
        let document = try #require(PDFDocument(url: source))
        let page = try #require(document.page(at: 0))
        let id = PageID()
        let expected = annotationRecords(pageID: id)
        for record in expected { page.addAnnotation(PDFAnnotationCodec.make(record)) }

        // A structural write protects slash-prefixed contents and FreeText DA. Reopen to restore /NM.
        document.insert(PDFPage(), at: 1)
        document.removePage(at: 1)
        try #require(document.write(to: first))
        let stage = try #require(PDFDocument(url: first))
        let stagePage = try #require(stage.page(at: 0))
        PDFAnnotationCodec.restorePersistedProperties(on: stagePage)
        for record in expected {
            let matches = stagePage.annotations.filter { PDFAnnotationCodec.kind(of: $0) == record.kind }
            try #require(matches.count == 1)
            #expect(matches[0].setValue(record.id, forAnnotationKey: .name))
        }
        try #require(stage.write(to: second))

        let final = try #require(PDFDocument(url: second))
        let reopened = try #require(final.page(at: 0))
        let writtenIDs = reopened.annotations.compactMap { $0.value(forAnnotationKey: .name) as? String }
        #expect(Set(writtenIDs).isSuperset(of: expected.map(\.id)))
        let actual = PDFAnnotationCodec.read(from: reopened, pageID: id)
        #expect(actual.count == AnnotationKind.allCases.count)
        for record in expected {
            let saved = try #require(actual.first { $0.id == record.id })
            let native = try #require(PDFAnnotationCodec.nativeAnnotation(id: record.id, on: reopened))
            #expect(saved.kind == record.kind)
            #expect(saved.contents == record.contents)
            #expect(saved.bounds == record.bounds)
            #expect(saved.color.isClose(to: record.color))
            #expect(saved.modificationDate == record.modificationDate)
            if let expectedQuads = record.quadPoints {
                #expect(saved.quadPoints == expectedQuads)
                #expect(native.quadrilateralPoints?.map(\.pointValue) == expectedQuads.flatMap { $0 })
            }
            if let points = record.linePoints {
                #expect(saved.linePoints?.0 == points.0)
                #expect(saved.linePoints?.1 == points.1)
                #expect(native.endLineStyle == (record.kind == .arrow ? .closedArrow : .none))
            }
            if let paths = record.inkPaths {
                let strokes = try #require(saved.inkPaths)
                #expect(strokes.map(\.count) == paths.map(\.count))
                for (p, q) in zip(strokes.joined(), paths.joined()) {
                    #expect(abs(p.x - q.x) < 0.01 && abs(p.y - q.y) < 0.01)
                }
            }
            if [.rectangle, .ellipse, .line, .arrow, .ink].contains(record.kind) {
                #expect(saved.lineWidth == record.lineWidth)
            }
            if record.kind == .stickyNote { #expect(native.iconType == .note) }
            if record.kind == .freeText {
                #expect(saved.fontSize == record.fontSize)
                #expect(native.alignment == .left)
            }
        }
    }

    private func annotationRecords(pageID: PageID) -> [AnnotationRecord] {
        let bounds = CGRect(x: 97.5, y: 121.25, width: 88, height: 48)
        let lines = [
            CGRect(x: 98.5, y: 145.25, width: 74, height: 16),
            CGRect(x: 102.5, y: 122.25, width: 80, height: 15)
        ]
        let quads = PDFAnnotationCodec.localQuadPoints(for: lines, relativeTo: bounds)
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 4, y: 6))
        path.curve(to: CGPoint(x: 72, y: 30), controlPoint1: CGPoint(x: 9, y: 45), controlPoint2: CGPoint(x: 48, y: 1))
        path.move(to: CGPoint(x: 4, y: 12))
        path.line(to: CGPoint(x: 60, y: 28))
        let strokes = PDFAnnotationCodec.flattenedPolylines(from: path)
        #expect(strokes.count == 2 && strokes[0].count > 3)
        #expect(quads[0] == [CGPoint(x: 1, y: 40), CGPoint(x: 75, y: 40), CGPoint(x: 1, y: 24), CGPoint(x: 75, y: 24)])
        return AnnotationKind.allCases.map { kind in
            var record = AnnotationRecord(
                id: "fixture-\(kind.rawValue)", pageID: pageID, kind: kind, bounds: bounds,
                color: RGBAColor(red: 0.23, green: 0.51, blue: 0.76, alpha: 0.8), contents: "/评注 \(kind.rawValue)",
                modificationDate: Date(timeIntervalSince1970: 1_724_000_000)
            )
            switch kind {
            case .highlight, .underline, .strikeOut: record.quadPoints = quads
            case .line, .arrow:
                record.linePoints = (CGPoint(x: 3.5, y: 8), CGPoint(x: 81.5, y: 35))
                record.lineWidth = 2.5
            case .ink:
                record.inkPaths = strokes
                record.lineWidth = 3
            case .freeText: record.fontSize = 13
            case .rectangle, .ellipse: record.lineWidth = 2.5
            default: break
            }
            return record
        }
    }

    @Test func missingIDPopupGroupingAndEditing() throws {
        let document = try #require(PDFDocument(data: EngineFixture.data(pages: 1)))
        let page = try #require(document.page(at: 0))
        let bounds = CGRect(x: 8, y: 10, width: 22, height: 22)
        let note = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
        let popup = PDFAnnotation(bounds: bounds, forType: .popup, withProperties: nil)
        popup.contents = "Popup-only text"
        note.popup = popup
        page.addAnnotation(note)
        page.addAnnotation(popup)
        let id = PageID()
        var records = PDFAnnotationCodec.read(from: page, pageID: id)
        try #require(records.count == 1)
        #expect(records[0].contents == "Popup-only text")
        #expect(!records[0].id.isEmpty)
        #expect(PDFAnnotationCodec.read(from: page, pageID: id)[0].id == records[0].id)
        records[0].contents = "Revised"
        records[0].bounds = bounds.offsetBy(dx: 6, dy: 11)
        try PDFAnnotationCodec.update(records[0], on: page)
        #expect(note.contents == "Revised")
        #expect(note.bounds == records[0].bounds)
        try PDFAnnotationCodec.remove(id: records[0].id, from: page)
        #expect(page.annotations.isEmpty)
        #expect(throws: PDFAnnotationCodec.CodecError.self) { try PDFAnnotationCodec.update(records[0], on: page) }
    }

    @Test func nestedOutlineRoundTripAndClear() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.pdf")
        let saved = directory.appendingPathComponent("saved.pdf")
        let cleared = directory.appendingPathComponent("cleared.pdf")
        try EngineFixture.data(pages: 3).write(to: source)
        let doc = try #require(PDFDocument(url: source))
        let ids = PageIdentityTable(document: doc)
        let anchor = PageAnchor(pageID: ids.pageIDs[2], point: CGPoint(x: 85.75, y: 421.25), zoom: 1.5)
        let branch = OutlineNode(title: "Branch", children: [OutlineNode(title: "叶", anchor: anchor)])
        let forest = [OutlineNode(title: "Folder", isOpen: true, children: [branch]), OutlineNode(title: "Empty folder")]
        try PDFOutlineCodec.write(forest, to: doc, identities: ids)
        doc.insert(PDFPage(), at: 3)
        doc.removePage(at: 3)
        try #require(doc.write(to: saved))
        let read = try #require(PDFDocument(url: saved))
        let readIDs = try PageIdentityTable(document: read, pageIDs: ids.pageIDs)
        let disk = PDFOutlineCodec.read(from: read, identities: readIDs)
        #expect(disk.map(\.title) == ["Folder", "Empty folder"])
        let folder = try #require(disk.first)
        #expect(folder.anchor == nil && folder.isOpen)
        let nested = try #require(folder.children.first)
        #expect(nested.title == "Branch" && !nested.isOpen)
        #expect(nested.children.count == 1)
        #expect(nested.children.first?.anchor == anchor)
        #expect(nested.children.first?.title == "叶")
        let broken = OutlineNode(title: "Missing page", anchor: PageAnchor(pageID: PageID()))
        #expect(throws: PDFOutlineCodec.CodecError.self) { try PDFOutlineCodec.write([broken], to: read, identities: readIDs) }
        #expect(read.outlineRoot?.numberOfChildren == 2)
        try PDFOutlineCodec.write([], to: read, identities: readIDs)
        #expect(read.outlineRoot?.numberOfChildren == 0)
        read.insert(PDFPage(), at: 3)
        read.removePage(at: 3)
        try #require(read.write(to: cleared))
        let final = try #require(PDFDocument(url: cleared))
        #expect(PDFOutlineCodec.read(from: final, identities: PageIdentityTable(document: final)).isEmpty)
    }

    @Test func importedPopupKeepsItsCommentAndPositionThroughInsertionAndReplacement() throws {
        let document = try #require(PDFDocument(data: linkedPopupFixture()))
        let page = try #require(document.page(at: 0)), id = PageID()
        let records = PDFAnnotationCodec.read(from: page, pageID: id)
        let note = try #require(records.first { $0.id == "note" })
        #expect(note.contents == "Popup-only comment")
        #expect(note.bounds == CGRect(x: 20, y: 40, width: 40, height: 30))
        #expect(abs(note.color.alpha - 0.73) < 0.001)
        let link = try #require(page.annotations.first { $0.type == "Link" })

        var inserted = AnnotationRecord(
            id: "shape", pageID: id, kind: .ellipse, bounds: note.bounds,
            color: RGBAColor(red: 0, green: 0.4, blue: 1), contents: "Overlapping shape"
        )
        try PDFAnnotationCodec.add(inserted, to: page, at: 0)
        #expect(page.annotations.filter { $0.type == "Popup" }.count == 1)
        #expect(page.annotations.filter { $0.type != "Popup" }.compactMap(\.type) == ["Circle", "Text", "Link"])
        inserted.kind = .rectangle
        try PDFAnnotationCodec.update(inserted, on: page)
        #expect(page.annotations.filter { $0.type != "Popup" }.compactMap(\.type) == ["Square", "Text", "Link"])
        #expect(page.annotations.filter { $0.type == "Popup" }.count == 1)
        #expect(page.annotations.last { $0.type == "Link" } === link)
        let duplicate = AnnotationRecord(id: "link", pageID: id, kind: .line, bounds: .zero, color: inserted.color)
        #expect(throws: PDFAnnotationCodec.CodecError.self) { try PDFAnnotationCodec.add(duplicate, to: page) }
        var edited = note
        edited.bounds = CGRect(x: 20, y: 46, width: 24, height: 24)
        edited.color.alpha = 1
        try PDFAnnotationCodec.update(edited, on: page)
        let editedNote = try #require(PDFAnnotationCodec.read(from: page, pageID: id).first { $0.id == "note" })
        #expect(editedNote.color.alpha == 1 && editedNote.bounds == edited.bounds)
        try PDFAnnotationCodec.remove(id: note.id, from: page)
        #expect(page.annotations.compactMap(\.type) == ["Square", "Link"])
    }

    /// Independent ISO 32000 dictionaries with reciprocal popup links and a noneditable link neighbor.
    private func linkedPopupFixture() -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] /Resources <<>> /Annots [4 0 R 5 0 R 6 0 R] >>",
            "<< /Type /Annot /Subtype /Text /Rect [20 40 60 70] /C [1 .8 .2] /CA .73 /NM (note) /Popup 5 0 R >>",
            "<< /Type /Annot /Subtype /Popup /Rect [60 40 150 110] /Contents (Popup-only comment) /Parent 4 0 R >>",
            "<< /Type /Annot /Subtype /Link /Rect [10 10 80 25] /NM (link) /Dest [3 0 R /Fit] >>"
        ]
        var pdf = "%PDF-1.7\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { pdf += String(format: "%010d 00000 n \n", offset) }
        pdf += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(pdf.utf8)
    }
}
