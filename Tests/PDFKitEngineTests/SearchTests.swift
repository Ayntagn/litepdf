import PDFKit
import PDFKitEngine
import ReaderCore
import Testing

@Suite struct SearchTests {
    @Test func bilingualHitsHaveContextAndReconstructNativeSelections() async throws {
        let bytes = try EngineFixture.data(pages: 3)
        let ids = (0..<3).map { _ in PageID() }
        let doc = try #require(PDFDocument(data: bytes))
        let chinese = try await PDFSelectionHelper.search("中文导航", data: bytes, pageIDs: ids)
        #expect(chinese.map(\.pageID) == ids)
        #expect(chinese.map(\.pageIndex) == [0, 1, 2])
        let latin = try await PDFSelectionHelper.search("Latin COPY", data: bytes, pageIDs: ids)
        #expect(latin.map(\.pageIndex) == [0, 0, 1, 1, 2, 2])
        #expect(Set(latin.map(\.id)).count == 6)
        #expect(latin.allSatisfy { $0.matchText == "Latin copy" && $0.snippet.contains("Next Latin copy and") })
        for hit in chinese + latin {
            let page = try #require(doc.page(at: hit.pageIndex))
            let range = try #require(hit.matchRange)
            let selected = try #require(page.selection(for: range))
            #expect(selected.string == hit.matchText)
            #expect(selected.bounds(for: page) == hit.matchBounds)
            #expect(hit.matchBounds.width > 0 && hit.matchBounds.height > 0)
        }
        let wrapped = try await PDFSelectionHelper.search("中文导航 Next", data: bytes, pageIDs: ids)
        #expect(wrapped.count == 3)
        #expect(wrapped.first?.matchText.contains("\n") == true)
        #expect(try await PDFSelectionHelper.search("absent", data: bytes, pageIDs: ids).isEmpty)
    }

    @Test func groupingUsesTheLineAndTheCorrectPageOrigin() throws {
        let doc = try #require(PDFDocument(data: EngineFixture.data(pages: 2)))
        let ids = PageIdentityTable(document: doc)
        let selection = PDFSelection(document: doc)
        var expected: [[CGRect]] = []
        for index in 0..<2 {
            let page = try #require(doc.page(at: index))
            let body = try #require(page.string) as NSString
            let start = body.range(of: "中文导航")
            let end = body.range(of: "Latin copy")
            let range = NSRange(location: start.location, length: NSMaxRange(end) - start.location)
            let twoLines = try #require(page.selection(for: range))
            let rects = twoLines.selectionsByLine().map { $0.bounds(for: page) }
            #expect(rects.count == 2)
            expected.append(rects)
            selection.add(twoLines)
        }
        let groups = PDFSelectionHelper.geometry(for: selection, identities: ids)
        #expect(groups.map(\.pageID) == ids.pageIDs)
        for (index, group) in groups.enumerated() {
            #expect(group.lineBounds == expected[index])
            let bounds = expected[index].reduce(CGRect.null) { $0.union($1) }
            #expect(group.bounds == bounds)
            for (rect, quad) in zip(expected[index], group.quadPoints) {
                let pageQuad = quad.map { CGPoint(x: $0.x + bounds.minX, y: $0.y + bounds.minY) }
                #expect(pageQuad == [CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
                                     CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY)])
            }
        }
    }

    @Test func cancellationAndStalePageMapping() async throws {
        let data = try EngineFixture.data(pages: 2)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PDFSelectionHelper.search("not present", data: data, pageIDs: [PageID(), PageID()])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        await #expect(throws: (any Error).self) { try await PDFSelectionHelper.search("find", data: data, pageIDs: []) }
        #expect(try await PDFSelectionHelper.search("  ", data: data, pageIDs: []).isEmpty)
    }
}
