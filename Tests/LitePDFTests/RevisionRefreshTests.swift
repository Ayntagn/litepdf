import AppKit
import CoreText
import DocumentStore
import ReaderCore
import Testing
@testable import LitePDF

@MainActor struct RevisionRefreshTests {
    @MainActor private final class SnapshotGate {
        var holding = true
        var paused: CheckedContinuation<Void, Never>?
        var returned = 0

        func read(_ session: DocumentSession) async throws -> Data {
            let data = try await session.pageSnapshotData()
            if holding { await withCheckedContinuation { paused = $0 } }
            returned += 1
            return data
        }

        func release() {
            holding = false
            paused?.resume()
            paused = nil
        }
    }

    private func document() throws -> (DocumentSession, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-revisions-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 240, height: 300)
        let context = try #require(CGContext(file as CFURL, mediaBox: &box, nil))
        for number in 1...2 {
            context.beginPDFPage(nil)
            let line = NSAttributedString(string: "Chapter \(number)", attributes: [.font: NSFont.systemFont(ofSize: 14)])
            context.textPosition = CGPoint(x: 20, y: 200)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
        }
        context.closePDF()
        return (try DocumentSession(url: file), file)
    }

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    private func prepareQuery(in sidebar: SidebarContainerViewController) throws -> NSTableView {
        let view = sidebar.search.view
        let field = try #require(view.subviews.compactMap { $0 as? NSSearchField }.first)
        field.stringValue = "Chapter"
        let scroll = try #require(view.subviews.compactMap { $0 as? NSScrollView }.first)
        return try #require(scroll.documentView as? NSTableView)
    }

    private func note(on session: DocumentSession) -> AnnotationRecord {
        AnnotationRecord(pageID: session.identities.pageIDs[0], kind: .stickyNote,
                         bounds: CGRect(x: 10, y: 50, width: 24, height: 24),
                         color: AnnotationColor.yellow.color(for: .stickyNote), contents: "A note")
    }

    @Test func outlineSkipsSerializationAndRapidAnnotationsShareOneThumbnailSnapshot() async throws {
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let sidebar = SidebarContainerViewController()
        let results = try prepareQuery(in: sidebar)
        var searchClears = 0
        sidebar.search.onClear = { searchClears += 1 }
        var reads: [DocumentRevision] = []
        let refresh = ReaderSnapshotRefresh(debounce: .milliseconds(70)) { source in
            reads.append(source.pageContentRevision)
            return try await source.pageSnapshotData()
        }
        defer { refresh.cancel() }
        refresh.update(session, sidebar: sidebar)
        try await wait { results.numberOfRows == 2 && sidebar.thumbnails.snapshotRevision == 0 }
        #expect(reads == [0])
        let initialClears = searchClears

        try session.apply(.replaceOutline(before: [], after: [OutlineNode(title: "Chapter")]))
        refresh.update(session, sidebar: sidebar)
        session.undoManager.undo()
        refresh.update(session, sidebar: sidebar)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads == [0] && searchClears == initialClears)

        let annotation = note(on: session)
        var updated = annotation
        updated.contents = "Edited"
        try session.apply(.addAnnotation(annotation))
        refresh.update(session, sidebar: sidebar)
        try session.apply(.updateAnnotation(before: annotation, after: updated))
        refresh.update(session, sidebar: sidebar)
        session.undoManager.undo()
        refresh.update(session, sidebar: sidebar)
        session.undoManager.redo()
        refresh.update(session, sidebar: sidebar)
        #expect(sidebar.thumbnails.snapshotRevision == 0 && results.numberOfRows == 2)
        try await wait { sidebar.thumbnails.snapshotRevision == 4 }
        #expect(reads == [0, 4] && searchClears == initialClears)

        let ids = session.identities.pageIDs
        try session.apply(.rotatePage(id: ids[0], before: 0, after: 90))
        refresh.update(session, sidebar: sidebar)
        try await wait { sidebar.thumbnails.snapshotRevision == 5 }
        #expect(reads == [0, 4, 5] && searchClears == initialClears)
        try session.apply(.reorderPages(before: ids, after: ids.reversed()))
        refresh.update(session, sidebar: sidebar)
        #expect(results.numberOfRows == 0)
        try await wait { sidebar.thumbnails.snapshotRevision == 6 && results.numberOfRows == 2 }
        #expect(reads == [0, 4, 5, 6] && searchClears > initialClears)
        var hit: SearchHit?
        sidebar.search.onHit = { hit = $0 }
        sidebar.search.navigate(by: 1)
        #expect(hit?.pageID == ids[1] && hit?.snippet.contains("Chapter 2") == true)
    }

    @Test func successfulThumbnailSnapshotRecoversMissingSearchBytesAfterAnError() async throws {
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let sidebar = SidebarContainerViewController()
        let results = try prepareQuery(in: sidebar)
        var reads = 0
        var clears = 0
        sidebar.search.onClear = { clears += 1 }
        let refresh = ReaderSnapshotRefresh(debounce: .zero) { source in
            reads += 1
            if reads == 1 { throw DocumentStoreError.verification("Initial snapshot failed") }
            return try await source.pageSnapshotData()
        }
        defer { refresh.cancel() }
        refresh.update(session, sidebar: sidebar)
        try await wait { reads == 1 }
        #expect(results.numberOfRows == 0 && sidebar.thumbnails.snapshotRevision == nil)
        let annotation = note(on: session)
        try session.apply(.addAnnotation(annotation))
        refresh.update(session, sidebar: sidebar)
        try await wait { sidebar.thumbnails.snapshotRevision == 1 && results.numberOfRows == 2 }
        let restoredClears = clears
        try session.apply(.removeAnnotation(annotation))
        refresh.update(session, sidebar: sidebar)
        try await wait { sidebar.thumbnails.snapshotRevision == 2 }
        #expect(reads == 3 && clears == restoredClears)
    }

    @Test func searchCanFinishDuringAnnotationEditsAndObsoleteDocumentsCannotInstall() async throws {
        let (session, file) = try document()
        defer { try? FileManager.default.removeItem(at: file) }
        let sidebar = SidebarContainerViewController()
        let results = try prepareQuery(in: sidebar)
        let gate = SnapshotGate()
        let refresh = ReaderSnapshotRefresh(debounce: .seconds(30), snapshot: gate.read)
        defer {
            gate.release()
            refresh.cancel()
        }
        refresh.update(session, sidebar: sidebar)
        try await wait { gate.paused != nil }
        try session.apply(.addAnnotation(note(on: session)))
        refresh.update(session, sidebar: sidebar)
        gate.release()
        try await wait { results.numberOfRows == 2 }
        #expect(sidebar.thumbnails.snapshotRevision == nil && gate.returned == 1)

        gate.holding = true
        let ids = session.identities.pageIDs
        try session.apply(.reorderPages(before: ids, after: ids.reversed()))
        refresh.update(session, sidebar: sidebar)
        try await wait { gate.paused != nil }
        let replacement = try DocumentSession(url: file)
        gate.holding = false
        refresh.update(replacement, sidebar: sidebar)
        try await wait { sidebar.thumbnails.snapshotRevision == 0 && results.numberOfRows == 2 }
        var clears = 0
        sidebar.search.onClear = { clears += 1 }
        gate.release()
        try await wait { gate.returned == 3 }
        #expect(sidebar.thumbnails.snapshotRevision == 0 && clears == 0)
        var hit: SearchHit?
        sidebar.search.onHit = { hit = $0 }
        sidebar.search.navigate(by: 1)
        #expect(hit?.pageID == replacement.identities.id(at: 0))
    }
}
