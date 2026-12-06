import CoreGraphics
import Foundation
import ReaderCore
import Testing

@Suite struct ReaderCoreTests {
    @Test func editOutlineAcrossBranches() throws {
        let leaf = OutlineNode(title: "Destination", anchor: PageAnchor(pageID: PageID()))
        let folder = OutlineNode(title: "Folder", isOpen: true)
        let second = OutlineNode(title: "Second")
        var tree = [folder, second]
        try tree.insert(leaf, under: folder.id)
        try tree.rename(leaf.id, to: "Revised")
        #expect(tree.find(leaf.id)?.title == "Revised")
        try tree.move(leaf.id, under: nil, at: 0)
        #expect(tree.map(\.id) == [leaf.id, folder.id, second.id])
        try tree.move(folder.id, under: second.id)
        #expect(tree.flattened().map(\.id) == [leaf.id, second.id, folder.id])
        #expect(try tree.remove(second.id).children == [folder])
        #expect(tree.count == 1)
        #expect(tree.first?.anchor == leaf.anchor)
    }

    @Test func invalidOutlineMovesAreAtomic() throws {
        let leaf = OutlineNode(title: "Leaf")
        let branch = OutlineNode(title: "Branch", children: [leaf])
        let root = OutlineNode(title: "Root", children: [branch])
        let original = [root]
        var tree = original
        #expect(throws: OutlineEditError.cycle) { try tree.move(root.id, under: leaf.id) }
        #expect(throws: OutlineEditError.cycle) { try tree.move(leaf.id, under: leaf.id) }
        #expect(throws: OutlineEditError.invalidIndex(8)) { try tree.move(branch.id, under: nil, at: 8) }
        let missing = UUID()
        #expect(throws: OutlineEditError.missingNode(missing)) { try tree.move(leaf.id, under: missing) }
        #expect(throws: OutlineEditError.duplicateID(leaf.id)) {
            try tree.insert(OutlineNode(title: "Duplicate", children: [leaf]), under: nil)
        }
        #expect(tree == original)
    }

    @Test func indentationReparentsToThePreviousSiblingAndBack() throws {
        let one = OutlineNode(title: "1")
        let two = OutlineNode(title: "2")
        let parent = OutlineNode(title: "Parent", children: [one, two])
        var tree = [parent]
        try tree.indent(two.id)
        #expect(tree.find(one.id)?.children == [two])
        try tree.outdent(two.id)
        #expect(tree == [parent])
        try tree.outdent(one.id)
        #expect(tree.map(\.id) == [parent.id, one.id])
        #expect(tree[0].children == [two])
        #expect(throws: OutlineEditError.alreadyAtRoot) { try tree.outdent(one.id) }
        #expect(throws: OutlineEditError.noPreviousSibling) { try tree.indent(parent.id) }
    }

    @Test func parseSortedPageIndices() throws {
        #expect(try PageRangeParser.parse(" 8-10, 1 - 3, 5, 3, 8-8",
                                          pageCount: 10) == [0, 1, 2, 4, 7, 8, 9])
        #expect(try PageRangeParser.parse("\n1\t", pageCount: 1) == [0])
        #expect(try PageRangeParser.parse("01-02,2-4", pageCount: 4) == [0, 1, 2, 3])
    }

    @Test(arguments: ["", " , ", "1,", ",1", "1,,3", "3-1", "0", "5", "1-5", "-1", "1-", "1-2-3",
                      "one", "1.5", "+2", "1 2", "999999999999999999999999999999999999"])
    func rejectInvalidRanges(_ expression: String) {
        #expect(throws: PageRangeError.self) { try PageRangeParser.parse(expression, pageCount: 4) }
    }

    @Test func reportInvalidPageNumberPrecisely() {
        #expect(throws: PageRangeError.outsideDocument(page: 12, pageCount: 10)) {
            try PageRangeParser.parse("2,10-12", pageCount: 10)
        }
        #expect(throws: PageRangeError.noPages) { try PageRangeParser.parse("1", pageCount: 0) }
    }

    @Test func annotationGeometryCodableAndColorTolerance() throws {
        let start = CGPoint(x: 2.5, y: 4), end = CGPoint(x: 9, y: 1.25)
        let color = RGBAColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 0.75)
        var record = AnnotationRecord(
            id: "注释", pageID: PageID(), kind: .arrow,
            bounds: CGRect(x: 10, y: 11, width: 24, height: 15), color: color, contents: "/文本",
            quadPoints: [[start, end, .zero, end]], linePoints: (start, end), inkPaths: [[start, end]],
            lineWidth: 2, fontSize: 11, modificationDate: Date(timeIntervalSince1970: 1_000)
        )
        let copy = try JSONDecoder().decode(AnnotationRecord.self, from: JSONEncoder().encode(record))
        #expect(copy == record)
        #expect(copy.linePoints?.1 == end)
        record.linePoints = nil
        #expect(copy != record)
        #expect(color.isClose(to: RGBAColor(red: 0.201, green: 0.5, blue: 0.7, alpha: 0.75)))
        #expect(!color.isClose(to: RGBAColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 0.7)))
        #expect(AnnotationKind.allCases.count == 10)
    }

    @Test func everyCommandRestoresItsOriginalPayload() {
        let page = PageID(), next = PageID()
        let outline = [OutlineNode(title: "Chapter", anchor: PageAnchor(pageID: page))]
        let record = AnnotationRecord(
            pageID: page, kind: .stickyNote, bounds: .zero,
            color: RGBAColor(red: 1, green: 1, blue: 0), contents: "Before"
        )
        var changed = record
        changed.contents = "After"
        let snapshot = PageSnapshot(id: page, index: 2, data: Data([5]), annotations: [record], outlineBeforeRemoval: outline)
        let commands: [EditCommand] = [
            .replaceOutline(before: [], after: outline), .addAnnotation(record),
            .updateAnnotation(before: record, after: changed), .removeAnnotation(record),
            .rotatePage(id: page, before: 270, after: 0), .reorderPages(before: [page, next], after: [next, page]),
            .insertPage(snapshot), .deletePage(snapshot)
        ]
        for command in commands { #expect(command.inverse.inverse == command) }
        #expect(EditCommand.deletePage(snapshot).inverse == .insertPage(snapshot))
    }
}
