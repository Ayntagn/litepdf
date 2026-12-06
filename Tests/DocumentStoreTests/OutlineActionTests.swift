import DocumentStore
import PDFKit
import PDFKitEngine
import ReaderCore
import Testing

@MainActor struct OutlineActionTests {
    /// Build the source outline dictionaries independently of PDFKit's writer.
    private func source(_ actions: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-outline-actions-\(UUID()).pdf")
        let first = 6
        var objects = ["<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>",
                       "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
                       "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] /Resources << >> /Contents 4 0 R >>",
                       "<< /Length 4 >>\nstream\nq Q\nendstream",
                       "<< /Type /Outlines /First \(first) 0 R /Last \(first + actions.count - 1) 0 R /Count \(actions.count) >>"]
        for (i, action) in actions.enumerated() {
            let previous = i == 0 ? "" : "/Prev \(first + i - 1) 0 R"
            let next = i == actions.count - 1 ? "" : "/Next \(first + i + 1) 0 R"
            objects.append("<< /Title (Entry \(i + 1)) /Parent 5 0 R \(previous) \(next) /A << \(action) >> >>")
        }
        var body = "%PDF-1.4\n"
        var offsets = [Int]()
        for (i, object) in objects.enumerated() {
            offsets.append(body.utf8.count)
            body += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = body.utf8.count
        body += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { body += String(format: "%010d 00000 n \n", offset) }
        body += "trailer\n<< /Root 1 0 R /Size \(objects.count + 1) >>\nstartxref\n\(xref)\n%%EOF\n"
        try Data(body.utf8).write(to: url)
        return url
    }

    @Test func importedActionsSurviveMovingRenamingDeletionUndoAndVerifiedSave() async throws {
        let file = try source(["/S /URI /URI (https://example.org/manual)",
                               "/S /Named /N /NextPage",
                               "/S /ResetForm /Fields [(Customer) (City)] /Flags 1",
                               "/S /GoTo /D [3 0 R /XYZ 20 180 1.5]"])
        defer { try? FileManager.default.removeItem(at: file) }
        let session = try DocumentSession(url: file)
        let original = session.outlineNodes
        try #require(original.count == 4)
        let url = try #require(URL(string: "https://example.org/manual"))
        #expect(original[0].action == .url(url) && !original[0].isFolder)
        #expect(original[1].action == .named(PDFActionNamedName.nextPage.rawValue))
        #expect(original[2].action == .resetForm(fields: ["Customer", "City"], includesListedFields: false))
        #expect(original[3].anchor?.point == CGPoint(x: 20, y: 180) && original[3].anchor?.zoom == 1.5)

        var moved = original
        let folder = OutlineNode(title: "References", isOpen: true)
        try moved.insert(folder)
        try moved.move(original[0].id, under: folder.id)
        try moved.rename(original[0].id, to: "Manual")
        try session.apply(.replaceOutline(before: original, after: moved))
        var removed = moved
        try removed.remove(original[0].id)
        try session.apply(.replaceOutline(before: moved, after: removed))
        session.undoManager.undo()
        session.undoManager.redo()
        session.undoManager.undo()
        var replaced = moved
        try replaced.setDestination(PageAnchor(pageID: session.identities.pageIDs[0]), for: original[0].id)
        #expect(replaced.find(original[0].id)?.action == nil)
        try session.apply(.replaceOutline(before: moved, after: replaced))
        session.undoManager.undo()
        #expect(session.outlineNodes == moved && session.lastUndoError == nil)
        try await session.save()
        let result = try #require(PDFDocument(url: file))
        let root = try #require(result.outlineRoot)
        let nested = try #require(root.child(at: 3)?.child(at: 0))
        #expect(nested.label == "Manual" && (nested.action as? PDFActionURL)?.url == url)
        #expect((root.child(at: 0)?.action as? PDFActionNamed)?.name == .nextPage)
        let reset = try #require(root.child(at: 1)?.action as? PDFActionResetForm)
        #expect(reset.fields == ["Customer", "City"] && !reset.fieldsIncludedAreCleared)
        #expect(root.child(at: 2)?.destination?.page === result.page(at: 0))
    }

    @Test func unrepresentableRemoteAndChainedOperandsCannotBeSilentlyLost() async throws {
        let file = try source(["/S /GoToR /F (External.pdf) /D [1 /XYZ 30 40 null]",
                               "/S /URI /URI (https://example.org/manual) /Next << /S /Named /N /NextPage >>"])
        defer { try? FileManager.default.removeItem(at: file) }
        let before = try Data(contentsOf: file)
        let session = try DocumentSession(url: file)
        let tree = session.outlineNodes
        try #require(tree.count == 2)
        for (node, expectedType) in zip(tree, ["GoToR", "URI"]) {
            guard case let .unsupported(type, fingerprint) = node.action else {
                Issue.record("Foreign action was mistaken for a folder")
                return
            }
            #expect(type == expectedType && fingerprint != nil && !node.isFolder)
        }
        #expect(throws: PDFOutlineCodec.CodecError.self) {
            try session.apply(.replaceOutline(before: tree, after: []))
        }
        #expect(session.revision == 0 && !session.isDirty && !session.undoManager.canUndo)
        let note = AnnotationRecord(pageID: session.identities.pageIDs[0], kind: .stickyNote,
                                    bounds: CGRect(x: 20, y: 20, width: 24, height: 24),
                                    color: RGBAColor(red: 1, green: 0.7, blue: 0.1), contents: "/forces structural write")
        try session.apply(.addAnnotation(note))
        // This version of Quartz drops /F and /D. Future writers may preserve the actions.
        do {
            try await session.save()
            let opened = try DocumentSession(url: file)
            #expect(opened.outlineNodes.map(\.action) == tree.map(\.action))
        } catch DocumentStoreError.verification {
            #expect(try Data(contentsOf: file) == before)
            #expect(session.isDirty)
        }
    }
}
