import AppKit
import CoreText
import DocumentStore
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing
@testable import LitePDF

@MainActor @Suite struct MultiPageAndReaderTests {
    private func makePDF(pages: Int, password: String? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-mp-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 320, height: 420)
        var auxiliary: [CFString: Any]? = nil
        if let password {
            auxiliary = [
                kCGPDFContextUserPassword: password,
                kCGPDFContextOwnerPassword: password + "-owner"
            ]
        }
        let ctx = try #require(CGContext(url as CFURL, mediaBox: &box, auxiliary as CFDictionary?))
        for number in 1...pages {
            ctx.beginPDFPage(nil)
            let line = NSAttributedString(string: "Section \(number) 中文测试", attributes: [.font: NSFont.systemFont(ofSize: 14)])
            ctx.textPosition = CGPoint(x: 24, y: 340)
            CTLineDraw(CTLineCreateWithAttributedString(line), ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return url
    }

    @Test func batchPageEditsUndoRedoAndSaveCleanly() async throws {
        let url = try makePDF(pages: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DocumentSession(url: url)
        let original = session.identities.pageIDs

        // Batch rotate pages 0 and 2 in one atomic undo group.
        try session.rotatePages([original[0], original[2]], by: 90)
        #expect(session.identities.page(for: original[0])?.rotation == 90)
        #expect(session.identities.page(for: original[1])?.rotation == 0)
        #expect(session.identities.page(for: original[2])?.rotation == 90)
        session.undoManager.undo()
        #expect(session.identities.page(for: original[0])?.rotation == 0)
        #expect(session.identities.page(for: original[2])?.rotation == 0)
        session.undoManager.redo()
        #expect(session.identities.page(for: original[2])?.rotation == 90)

        // Insert blank page after page 0.
        let blankID = try session.insertBlankPage(after: original[0])
        #expect(session.document.pageCount == 5)
        #expect(session.identities.index(of: blankID) == 1)

        // Duplicate 2 pages in one atomic undo group.
        let dupIDs = try session.duplicatePages([original[0], original[3]])
        #expect(dupIDs.count == 2 && session.document.pageCount == 7)
        session.undoManager.undo()
        #expect(session.document.pageCount == 5)
        session.undoManager.redo()
        #expect(session.document.pageCount == 7)

        // Batch delete 2 pages in one atomic undo group.
        try session.deletePages(dupIDs)
        #expect(session.document.pageCount == 5)
        try await session.save()
        let reopened = try #require(PDFDocument(url: url))
        #expect(reopened.pageCount == 5)
        #expect(reopened.page(at: 0)?.rotation == 90)
    }

    @Test func passwordProtectedPDFUnlocksSearchesAndSaves() async throws {
        let url = try makePDF(pages: 2, password: "secret-pass")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: (any Error).self) { _ = try DocumentSession(url: url) }
        #expect(throws: (any Error).self) { _ = try DocumentSession(url: url, password: "wrong") }
        let session = try DocumentSession(url: url, password: "secret-pass")
        #expect(session.document.pageCount == 2)
        let data = try await session.pageSnapshotData()
        let hits = try await PDFSelectionHelper.search("中文测试", data: data, pageIDs: session.identities.pageIDs, password: session.unlockPassword)
        #expect(hits.count == 2)
    }

    @Test func surgicalRefreshSkipsFullSerializationForSinglePageEdits() async throws {
        _ = NSApplication.shared
        let url = try makePDF(pages: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try DocumentSession(url: url)
        let sidebar = SidebarContainerViewController()
        _ = sidebar.view
        var snapshotCalls = 0
        let refresh = ReaderSnapshotRefresh(debounce: .zero, preferSurgicalRefresh: true) { source in
            snapshotCalls += 1
            return try await source.pageSnapshotData()
        }
        defer { refresh.cancel() }
        refresh.update(session, sidebar: sidebar)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while sidebar.thumbnails.snapshotRevision == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(snapshotCalls == 1)

        let note = AnnotationRecord(
            pageID: session.identities.pageIDs[0], kind: .stickyNote,
            bounds: CGRect(x: 20, y: 20, width: 24, height: 24),
            color: AnnotationColor.yellow.color(for: .stickyNote), contents: "Fast surgical"
        )
        try session.apply(.addAnnotation(note))
        refresh.update(session, sidebar: sidebar)
        try session.rotatePage(session.identities.pageIDs[1], by: 90)
        refresh.update(session, sidebar: sidebar)
        try await Task.sleep(for: .milliseconds(50))
        // Neither annotation nor rotation triggered full PDF serialization!
        #expect(snapshotCalls == 1)
        #expect(sidebar.thumbnails.snapshotRevision == session.pageContentRevision)
    }

    @Test func readingHistoryAndPreferencesStoreWorkCorrectly() throws {
        let p0 = PageID(), p1 = PageID(), p2 = PageID()
        let history = ReadingHistory()
        #expect(!history.canGoBack && !history.canGoForward)
        history.recordJump(from: PageAnchor(pageID: p0), to: p1)
        history.recordJump(from: PageAnchor(pageID: p1), to: p2)
        #expect(history.canGoBack && !history.canGoForward)
        let back1 = history.goBack(from: PageAnchor(pageID: p2))
        #expect(back1?.pageID == p1 && history.canGoForward)
        let back2 = history.goBack(from: PageAnchor(pageID: p1))
        #expect(back2?.pageID == p0 && !history.canGoBack)
        let fwd = history.goForward(from: PageAnchor(pageID: p0))
        #expect(fwd?.pageID == p1)
        history.prune(validPageIDs: [p0, p1])
        #expect(!history.canGoForward)

        let suiteName = "dev.litepdf.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = ReadingPreferencesStore(defaults: defaults)
        let url = try makePDF(pages: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        store.recordRecent(url)
        #expect(store.recentURLs().count == 1)
        let state = SavedReadingState(
            pageIndex: 1, displayModeRaw: PDFDisplayMode.twoUpContinuous.rawValue,
            displaysAsBook: true, fitMode: "page", scaleFactor: 1.25,
            readingThemeRaw: ReadingTheme.sepia.rawValue, updatedAt: 100
        )
        store.saveReadingState(state, for: url)
        #expect(store.readingState(for: url) == state)
        store.clearRecent()
        #expect(store.recentURLs().isEmpty)
    }

    @Test func readerWindowSupportsFourModesBookModeGridAndTheme() async {
        await #expect(processExitsWith: .success) { @MainActor in
            let url = try MultiPageAndReaderTests().makePDF(pages: 4)
            defer { try? FileManager.default.removeItem(at: url) }
            let session = try DocumentSession(url: url)
            let reader = ReaderWindowController()
            reader.display(session)
            try #require(reader.window?.tabbingMode == .preferred)

            let twoUpCont = NSMenuItem()
            twoUpCont.tag = 3
            reader.selectMode(twoUpCont)
            try #require(reader.pdf.displayMode == .twoUpContinuous)

            reader.toggleBookMode(nil)
            try #require(reader.pdf.displaysAsBook == true)

            let night = NSMenuItem()
            night.tag = ReadingTheme.darkInvert.rawValue
            reader.selectReadingTheme(night)
            try #require(reader.pdf.readingTheme == .darkInvert)

            reader.togglePanMode(nil)
            try #require(reader.pdf.isPanMode == true)

            reader.togglePageGrid(nil)
            try #require(reader.isShowingPageGrid == true)
            reader.togglePageGrid(nil)
            try #require(reader.isShowingPageGrid == false)
            exit(EXIT_SUCCESS)
        }
    }
}
