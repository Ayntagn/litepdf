import CoreGraphics
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing

struct PageMutatorTests {
    private func document(widths: [CGFloat]) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var media = CGRect(x: 0, y: 0, width: 400, height: 700)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &media, nil))
        for width in widths {
            var box = CGRect(x: 0, y: 0, width: width, height: 700)
            let value = Data(bytes: &box, count: MemoryLayout<CGRect>.size) as CFData
            context.beginPDFPage([kCGPDFContextMediaBox: value] as CFDictionary)
            context.fill(CGRect(x: 10, y: 10, width: 20, height: 20))
            context.endPDFPage()
        }
        context.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    @Test func rotationsInsertionsDeletionsAndReordersPreservePageObjects() throws {
        let doc = try document(widths: [311, 322, 333])
        let table = PageIdentityTable(document: doc)
        let edit = PDFPageMutator(identities: table)
        let original = table.pageIDs
        let first = try #require(table.page(for: original[0]))
        let note = PDFAnnotation(bounds: CGRect(x: 10, y: 40, width: 24, height: 24), forType: .text, withProperties: nil)
        note.contents = "Editor's note"
        note.setValue("page-one-note", forAnnotationKey: .name)
        first.addAnnotation(note)
        let bookmark = PDFOutline()
        bookmark.label = "First"
        bookmark.destination = PDFDestination(page: first, at: CGPoint(x: 20.5, y: 320.25))
        let root = PDFOutline()
        root.insertChild(bookmark, at: 0)
        doc.outlineRoot = root

        try edit.rotate(original[0], by: -90)
        #expect(first.rotation == 270)
        try edit.move(original[0], to: 2)
        #expect(table.id(for: first) == original[0])
        #expect(doc.page(at: 2) === first)
        #expect(table.pageIDs == [original[1], original[2], original[0]])
        let removed = try edit.delete(original[1])
        #expect(table.id(for: removed) == nil)
        #expect(table.page(for: original[1]) == nil)

        let other = try document(widths: [801, 802])
        let link = PDFAnnotation(bounds: CGRect(x: 20, y: 18, width: 80, height: 16), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.org")
        link.setValue("inserted-link", forAnnotationKey: .name)
        other.page(at: 1)?.addAnnotation(link)
        let newIDs = try edit.insertPages(from: other, indices: [1, 0], at: 1)
        #expect(newIDs.count == 2)
        #expect(Set(newIDs).isDisjoint(with: original))
        #expect(other.pageCount == 2)
        try edit.reorder([newIDs[1], original[2], original[0], newIDs[0]])
        #expect((0..<4).compactMap { doc.page(at: $0)?.bounds(for: .mediaBox).width } == [801, 333, 311, 802])
        #expect(table.page(for: original[0]) === first)
        #expect(table.index(of: original[0]) == 2)
        #expect(doc.outlineRoot?.child(at: 0)?.destination?.page === first)
        #expect(doc.outlineRoot?.child(at: 0)?.destination?.point == CGPoint(x: 20.5, y: 320.25))
        let subset = try edit.extract([original[0], newIDs[0]])
        #expect(subset.pageCount == 2)
        #expect(subset.page(at: 0)?.rotation == 270)
        #expect(subset.page(at: 0)?.annotations.first?.contents == "Editor's note")
        #expect(subset.page(at: 0)?.annotations.first?.value(forAnnotationKey: .name) as? String == "page-one-note")
        #expect(subset.page(at: 1)?.bounds(for: .mediaBox).width == 802)
        #expect(subset.page(at: 1)?.annotations.first?.value(forAnnotationKey: .name) as? String == "inserted-link")
        #expect(first.document === doc)
    }

    @Test func invalidOperationsAreAtomic() throws {
        let doc = try document(widths: [320, 380])
        let ids = PageIdentityTable(document: doc)
        let edit = PDFPageMutator(identities: ids)
        let before = ids.pageIDs
        #expect(throws: PDFPageEditError.self) { try edit.reorder([before[0], before[0]]) }
        #expect(throws: PDFPageEditError.self) { try edit.insertPages(from: doc, indices: [0, 2], at: 0) }
        #expect(throws: PDFPageEditError.self) { try edit.insertPages(from: doc, indices: [0], at: -1) }
        #expect(throws: PDFPageEditError.self) { try edit.rotate(before[0], by: 45) }
        #expect(throws: PDFPageEditError.self) { try edit.move(before[0], to: 2) }
        #expect(throws: PDFPageEditError.self) { try PageIdentityTable(document: doc, pageIDs: [before[0], before[0]]) }
        #expect(doc.pageCount == 2 && ids.pageIDs == before)
        #expect(ids.id(at: -1) == nil)
        #expect(ids.id(at: 2) == nil)
        let sameDocument = try edit.insertPages(from: doc, indices: [1, 0], at: 0)
        #expect(ids.pageIDs == sameDocument + before)
        #expect(doc.page(at: 0)?.bounds(for: .mediaBox).width == 380)
    }
}
