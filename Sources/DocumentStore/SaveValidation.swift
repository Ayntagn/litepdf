import PDFKit
import PDFKitEngine
import ReaderCore

public enum DocumentStoreError: LocalizedError {
    case unreadable(URL), locked, staleEdit, invalidEdit(String), verification(String), writeFailed

    public var errorDescription: String? {
        switch self {
        case .unreadable(let url): "Could not open \(url.lastPathComponent) as a PDF."
        case .locked: "The PDF requires a password before it can be opened."
        case .staleEdit: "The document changed before this edit could be applied."
        case .invalidEdit(let reason): reason
        case .verification(let reason): "The staged PDF failed verification. \(reason)"
        case .writeFailed: "PDFKit could not write the staged PDF."
        }
    }
}

private let geometryTolerance: CGFloat = 0.01

private func near(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
    lhs == rhs || abs(lhs - rhs) <= geometryTolerance
}

private func samePoint(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
    near(lhs.x, rhs.x) && near(lhs.y, rhs.y)
}

private func sameBounds(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    samePoint(lhs.origin, rhs.origin) && near(lhs.width, rhs.width) && near(lhs.height, rhs.height)
}

/// Reading the model codec assigns missing names. Verify native IDs before calling it.
private func name(of annotation: PDFAnnotation) -> String? {
    guard let id = annotation.value(forAnnotationKey: .name) as? String, !id.isEmpty else { return nil }
    return id
}

struct PageProof {
    let rotation: Int
    let mediaBox: CGRect
    let cropBox: CGRect
    let text: String?
    let inventory: PDFAnnotationInventory

    init(_ page: PDFPage, verifyPageOrder: Bool) {
        rotation = page.rotation
        mediaBox = page.bounds(for: .mediaBox)
        cropBox = page.bounds(for: .cropBox)
        text = verifyPageOrder ? page.string : nil
        inventory = PDFAnnotationInventory(page: page)
    }

    init(metrics: CGPDFInspection.PageMetrics) {
        rotation = metrics.rotation
        mediaBox = metrics.mediaBox
        cropBox = metrics.cropBox
        text = nil
        inventory = .empty
    }

    func verifyMetrics(_ metrics: CGPDFInspection.PageMetrics, at index: Int) throws {
        guard metrics.rotation == rotation, sameBounds(mediaBox, metrics.mediaBox),
              sameBounds(cropBox, metrics.cropBox), !metrics.hasAnnotations else {
            throw DocumentStoreError.verification("The content, boxes or rotation of page \(index + 1) changed.")
        }
    }

    func verifyPage(_ page: PDFPage, at index: Int) throws {
        guard page.rotation == rotation else {
            throw DocumentStoreError.verification("The rotation of page \(index + 1) changed (\(rotation) -> \(page.rotation)).")
        }
        guard sameBounds(mediaBox, page.bounds(for: .mediaBox)),
              sameBounds(cropBox, page.bounds(for: .cropBox)) else {
            throw DocumentStoreError.verification("The boxes of page \(index + 1) changed.")
        }
        if let text, text != page.string {
            let expectedNorm = text.precomposedStringWithCompatibilityMapping
            let actualNorm = (page.string ?? "").precomposedStringWithCompatibilityMapping
            if expectedNorm != actualNorm {
                if rotation % 180 != 0 {
                    let bag: (String) -> [Character] = { $0.filter { !$0.isWhitespace }.sorted() }
                    guard bag(expectedNorm) == bag(actualNorm) else {
                        throw DocumentStoreError.verification("The content of page \(index + 1) changed.")
                    }
                } else {
                    throw DocumentStoreError.verification("The content of page \(index + 1) changed.")
                }
            }
        }
    }
}

enum SaveValidation {
    /// An independently opened base has no knowledge of IDs that the live session assigned
    /// to unnamed annotations. Bind them before replay so update and remove find the same objects.
    static func bind(_ records: [AnnotationRecord], to page: PDFPage) throws {
        PDFAnnotationCodec.restorePersistedProperties(on: page)
        let annotations = page.annotations.filter { PDFAnnotationCodec.kind(of: $0) != nil }
        guard annotations.count == records.count, Set(records.map(\.id)).count == records.count else {
            throw DocumentStoreError.verification("The source annotation inventory is inconsistent.")
        }
        var consumed = Set<Int>()
        for (position, record) in records.enumerated() {
            func matches(_ index: Int) -> Bool {
                let annotation = annotations[index]
                return !consumed.contains(index) && PDFAnnotationCodec.kind(of: annotation) == record.kind
                    && sameBounds(annotation.bounds, record.bounds)
                    && (name(of: annotation).map { $0 == record.id } ?? true)
            }
            let candidate = matches(position) ? position : annotations.indices.first(where: matches)
            guard let index = candidate, !record.id.isEmpty else {
                throw DocumentStoreError.verification("Could not identify source annotation \(record.id).")
            }
            consumed.insert(index)
            if name(of: annotations[index]) != record.id {
                guard annotations[index].setValue(record.id, forAnnotationKey: .name) else {
                    throw DocumentStoreError.verification("Could not assign annotation ID \(record.id).")
                }
            }
        }
    }

    static func verifyRecords(_ expected: [AnnotationRecord], on page: PDFPage, id: PageID, index: Int) throws {
        let native = page.annotations.filter { PDFAnnotationCodec.kind(of: $0) != nil }
        let ids = native.compactMap { name(of: $0) }
        guard ids.count == native.count, Set(ids).count == ids.count, ids == expected.map(\.id) else {
            throw DocumentStoreError.verification("Annotation IDs, count or stacking order changed on page \(index + 1).")
        }
        let actual = PDFAnnotationCodec.read(from: page, pageID: id)
        let byID = Dictionary(uniqueKeysWithValues: actual.map { ($0.id, $0) })
        for record in expected {
            guard let value = byID[record.id], equivalent(record, value) else {
                throw DocumentStoreError.verification("Annotation \(record.id) changed on page \(index + 1).")
            }
        }
    }

    private static func equivalent(_ a: AnnotationRecord, _ b: AnnotationRecord) -> Bool {
        guard a.pageID == b.pageID, a.kind == b.kind, a.contents == b.contents, sameBounds(a.bounds, b.bounds),
              a.color.isClose(to: b.color) else { return false }
        if [.rectangle, .ellipse, .line, .arrow, .ink].contains(a.kind), !near(a.lineWidth, b.lineWidth) {
            return false
        }
        if let size = a.fontSize, !near(size, b.fontSize ?? -.infinity) { return false }
        if let date = a.modificationDate, b.modificationDate.map({ abs(date.timeIntervalSince($0)) <= 1 }) != true {
            return false
        }
        if let (start, end) = a.linePoints {
            guard let (otherStart, otherEnd) = b.linePoints, samePoint(start, otherStart), samePoint(end, otherEnd) else {
                return false
            }
        }
        return samePaths(a.quadPoints, b.quadPoints) && samePaths(a.inkPaths, b.inkPaths)
    }

    private static func samePaths(_ a: [[CGPoint]]?, _ b: [[CGPoint]]?) -> Bool {
        guard let a else { return true }
        guard let b, a.count == b.count else { return false }
        return zip(a, b).allSatisfy { lhs, rhs in
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(samePoint)
        }
    }

    static func sameOutline(_ expected: [OutlineNode], _ actual: [OutlineNode]) -> Bool {
        guard expected.count == actual.count else { return false }
        return zip(expected, actual).allSatisfy { lhs, rhs in
            lhs.title == rhs.title && (lhs.children.isEmpty || lhs.isOpen == rhs.isOpen)
                && sameAnchor(lhs.anchor, rhs.anchor) && sameAction(lhs.action, rhs.action)
                && sameOutline(lhs.children, rhs.children)
        }
    }

    private static func sameAction(_ lhs: OutlineAction?, _ rhs: OutlineAction?) -> Bool {
        if case .unsupported(_, nil) = lhs { return false }
        return lhs == rhs
    }

    private static func sameAnchor(_ a: PageAnchor?, _ b: PageAnchor?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        guard a.pageID == b.pageID else { return false }
        if let point = a.point, b.point.map({ samePoint(point, $0) }) != true { return false }
        if let zoom = a.zoom, b.zoom.map({ near(zoom, $0) }) != true { return false }
        return true
    }
}
