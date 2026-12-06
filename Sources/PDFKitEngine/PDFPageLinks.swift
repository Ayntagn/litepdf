import PDFKit
import ReaderCore

/// PDFKit copies the numerical destination of a Link when a page moves between documents.
/// Resolve the destination while the page still belongs to its source and rebind the copy by PageID.
public enum PDFPageLinks {
    public static func read(on id: PageID, in table: PageIdentityTable, touching edited: PageID? = nil,
                            keepingTargets: Set<PageID>? = nil) throws -> [PageLink] {
        guard table.mayHaveAnnotations(for: id) else { return [] }
        guard let page = table.page(for: id) else { throw PDFPageEditError.unknownPage }
        let native = page.annotations.filter { $0.type == "Link" }
        guard !native.isEmpty else { return [] }
        let stored = storedLinks(on: page)
        var links: [PageLink] = []
        for (index, annotation) in native.enumerated() {
            let dictionary = stored.indices.contains(index) ? stored[index] : nil
            let action = dictionary.flatMap { StoredOutlineAction.dictionary("A", in: $0) }
            let local = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
            guard let local, let page = local.page, let target = table.id(for: page) else {
                // An inbound link with an unresolved target cannot point to a live edited page.
                if edited == nil || edited == id {
                    let hasTarget = annotation.value(forAnnotationKey: .destination) != nil
                        || annotation.action is PDFActionGoTo
                    if hasTarget { throw unsupported(id, in: table) }
                }
                continue
            }
            if let edited, edited != id && edited != target { continue }
            if let dictionary {
                let operand = action.flatMap { object("D", in: $0) } ?? object("Dest", in: dictionary)
                // PDFDestination's public initializer writes XYZ. Reconstructing a Fit action
                // that way silently changes its zoom behavior. A chained action also needs its operands.
                if let action, object("Next", in: action) != nil { throw unsupported(id, in: table) }
                // An omitted page has no destination in the extracted file. Its link can be
                // deactivated without reconstructing its source document's Fit operands.
                if keepingTargets?.contains(target) != false, let operand,
                   destinationMode(operand, in: table.document) != "XYZ" { throw unsupported(id, in: table) }
            }
            links.append(PageLink(source: id, ordinal: index,
                                  destination: PageAnchor(pageID: target, point: local.point, zoom: local.zoom)))
        }
        return links
    }

    private static func unsupported(_ id: PageID, in table: PageIdentityTable) -> PDFPageEditError {
        let pageNumber = (table.index(of: id) ?? 0) + 1
        return .annotationMismatch("PDFKit cannot faithfully copy an internal link destination on page \(pageNumber).")
    }

    private static func storedLinks(on page: PDFPage) -> [CGPDFDictionaryRef] {
        var array: CGPDFArrayRef?
        guard let dictionary = page.pageRef?.dictionary,
              CGPDFDictionaryGetArray(dictionary, "Annots", &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).compactMap { index in
            var annot: CGPDFDictionaryRef?, subtype: UnsafePointer<CChar>?
            guard CGPDFArrayGetDictionary(array, index, &annot), let annot,
                  CGPDFDictionaryGetName(annot, "Subtype", &subtype), let subtype,
                  String(cString: subtype) == "Link" else { return nil }
            return annot
        }
    }

    private static func object(_ key: String, in dictionary: CGPDFDictionaryRef) -> CGPDFObjectRef? {
        var result: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dictionary, key, &result) ? result : nil
    }

    private static func destinationMode(_ operand: CGPDFObjectRef, in document: PDFDocument) -> String? {
        func mode(_ object: CGPDFObjectRef) -> String? {
            var dictionary: CGPDFDictionaryRef?
            var value = object
            if CGPDFObjectGetValue(object, .dictionary, &dictionary), let dictionary {
                guard let dest = Self.object("D", in: dictionary) else { return nil }
                value = dest
            }
            var array: CGPDFArrayRef?, kind: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(value, .array, &array), let array,
                  CGPDFArrayGetName(array, 1, &kind), let kind else { return nil }
            return String(cString: kind)
        }
        if CGPDFObjectGetType(operand) == .array { return mode(operand) }
        guard let root = document.documentRef?.catalog else { return nil }
        var name: UnsafePointer<CChar>?, string: CGPDFStringRef?
        if CGPDFObjectGetValue(operand, .name, &name), let name,
           let names = StoredOutlineAction.dictionary("Dests", in: root) {
            return object(String(cString: name), in: names).flatMap(mode)
        }
        guard CGPDFObjectGetValue(operand, .string, &string), let string,
              let key = CGPDFStringCopyTextString(string) as String?,
              let names = StoredOutlineAction.dictionary("Names", in: root),
              let tree = StoredOutlineAction.dictionary("Dests", in: names) else { return nil }
        var nodes = [tree]
        var visited = Set<CGPDFDictionaryRef>()
        while let node = nodes.popLast(), visited.insert(node).inserted {
            var entries: CGPDFArrayRef?, kids: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Names", &entries), let entries {
                for index in stride(from: 0, to: CGPDFArrayGetCount(entries) - 1, by: 2) {
                    var label: CGPDFStringRef?, value: CGPDFObjectRef?
                    if CGPDFArrayGetString(entries, index, &label), let label,
                       CGPDFStringCopyTextString(label) as String? == key,
                       CGPDFArrayGetObject(entries, index + 1, &value), let value { return mode(value) }
                }
            }
            if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
                for index in 0..<CGPDFArrayGetCount(kids) {
                    var child: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(kids, index, &child), let child { nodes.append(child) }
                }
            }
        }
        return nil
    }
}

public struct PDFPageLinkBindings {
    private let entries: [(PDFAnnotation, PDFDestination?)]

    /// Resolves every annotation before changing any. A missing target clears a link leaving an extracted subset.
    public init(_ links: [PageLink], source: (PageID) -> PDFPage?, target: (PageID) -> PDFPage?) throws {
        var pages: [PageID: [PDFAnnotation]] = [:]
        entries = try links.map { link in
            if pages[link.source] == nil {
                guard let page = source(link.source) else { throw PDFPageEditError.unknownPage }
                pages[link.source] = page.annotations.filter { $0.type == "Link" }
            }
            guard let annotations = pages[link.source], annotations.indices.contains(link.ordinal) else {
                throw PDFPageEditError.annotationMismatch("A copied page lost a link annotation.")
            }
            let destination = target(link.destination.pageID).map { page in
                let unspecified = kPDFDestinationUnspecifiedValue
                let point = link.destination.point ?? CGPoint(x: unspecified, y: unspecified)
                let result = PDFDestination(page: page, at: point)
                result.zoom = link.destination.zoom ?? unspecified
                return result
            }
            return (annotations[link.ordinal], destination)
        }
    }

    public func apply() {
        for (annotation, destination) in entries {
            annotation.action = nil
            annotation.destination = destination
        }
    }

    public func verify() throws {
        for (annotation, expected) in entries {
            let actual = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
            if let expected {
                // Quartz rounds reserialized PDF real numbers. Keep sub-point fidelity and an exact page identity.
                guard let actual, actual.page === expected.page,
                      abs(actual.point.x - expected.point.x) <= 0.01, abs(actual.point.y - expected.point.y) <= 0.01,
                      abs(actual.zoom - expected.zoom) <= 0.0001 else {
                    throw PDFPageEditError.annotationMismatch("An internal link changed its page, position or zoom.")
                }
            } else if actual != nil || annotation.action != nil {
                throw PDFPageEditError.annotationMismatch("A link still points outside the extracted pages.")
            }
        }
    }
}

struct CopiedPageLinks {
    let ids: [PageID]
    let links: [[PageLink]]

    init(_ ids: [PageID], from table: PageIdentityTable) throws {
        self.ids = ids
        let selected = Set(ids)
        links = try ids.map { try PDFPageLinks.read(on: $0, in: table, keepingTargets: selected) }
    }

    func bindings(in document: PDFDocument, startingAt start: Int = 0) throws -> [PDFPageLinkBindings] {
        let first = Dictionary(ids.enumerated().map { ($1, start + $0) }, uniquingKeysWith: { a, _ in a })
        return try ids.enumerated().compactMap { index, id in
            guard !links[index].isEmpty else { return nil }
            return try PDFPageLinkBindings(links[index], source: { _ in document.page(at: start + index) },
                target: { target in
                    // When a caller extracts a page twice, its self-link stays on that same copy.
                    if target == id { return document.page(at: start + index) }
                    return first[target].flatMap(document.page(at:))
                })
        }
    }
}
