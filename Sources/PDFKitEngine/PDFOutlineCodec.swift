import PDFKit
import ReaderCore

public enum PDFOutlineCodec {
    public enum CodecError: LocalizedError {
        case missingPage(PageID)
        case unsupportedAction(title: String, type: String)
        case multipleTargets(String)

        public var errorDescription: String? {
            switch self {
            case .missingPage(let id): "The bookmark points to a missing page (\(id.rawValue))."
            case let .unsupportedAction(title, type):
                "PDFKit cannot preserve the \(type) action on “\(title)” when rewriting this bookmark tree."
            case .multipleTargets(let title): "“\(title)” has both a destination and an action."
            }
        }
    }

    public static func read(from document: PDFDocument, identities: PageIdentityTable) -> [OutlineNode] {
        guard let root = document.outlineRoot else { return [] }
        // The backing CGPDFDocument reflects the file. Once the live root has been replaced,
        // consult the new native tree; the original raw sibling positions may no longer match.
        let storedRoot = objc_getAssociatedObject(root, editedRootKey) == nil
            ? document.documentRef?.catalog.flatMap { StoredOutlineAction.dictionary("Outlines", in: $0) } : nil
        func readChildren(_ parent: PDFOutline, stored: CGPDFDictionaryRef?) -> [OutlineNode] {
            var sibling = stored.flatMap { StoredOutlineAction.dictionary("First", in: $0) }
            return (0..<parent.numberOfChildren).compactMap { index in
                let original = sibling
                sibling = original.flatMap { StoredOutlineAction.dictionary("Next", in: $0) }
                guard let child = parent.child(at: index) else { return nil }
                let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination
                let anchor = destination.flatMap { destination -> PageAnchor? in
                    guard let page = destination.page, let id = identities.id(for: page) else { return nil }
                    let unspecified = kPDFDestinationUnspecifiedValue
                    return PageAnchor(
                        pageID: id,
                        point: destination.point == CGPoint(x: unspecified, y: unspecified) ? nil : destination.point,
                        zoom: destination.zoom > 0 && destination.zoom != unspecified ? destination.zoom : nil
                    )
                }
                let action = StoredOutlineAction.read(child.action, stored: original, hasDestination: anchor != nil)
                return OutlineNode(title: child.label ?? "", anchor: action == nil ? anchor : nil, action: action,
                                   isOpen: child.isOpen, children: readChildren(child, stored: original))
            }
        }
        return readChildren(root, stored: storedRoot)
    }

    private final class EditedRoot: NSObject {}
    private static var editedRootKey: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(EditedRoot.self as AnyObject).toOpaque()) }

    public static func write(_ nodes: [OutlineNode], to document: PDFDocument, identities: PageIdentityTable,
                             replacing before: [OutlineNode]? = nil) throws {
        // Deleting an unsupported subtree would also make its Undo impossible. Check the
        // previous model before touching the live PDF or registering the edit.
        let original = before ?? read(from: document, identities: identities)
        for node in original.flattened() {
            if case .unsupported(let type, _) = node.action { throw CodecError.unsupportedAction(title: node.title, type: type) }
        }

        func build(_ model: OutlineNode) throws -> PDFOutline {
            let outline = PDFOutline()
            outline.label = model.title
            guard model.action == nil || model.anchor == nil else { throw CodecError.multipleTargets(model.title) }
            if let anchor = model.anchor {
                guard let page = identities.page(for: anchor.pageID) else { throw CodecError.missingPage(anchor.pageID) }
                let unspecified = kPDFDestinationUnspecifiedValue
                let destination = PDFDestination(page: page, at: anchor.point ?? CGPoint(x: unspecified, y: unspecified))
                if let zoom = anchor.zoom { destination.zoom = zoom }
                outline.destination = destination
            } else if let action = model.action {
                switch action {
                case .url(let url): outline.action = PDFActionURL(url: url)
                case .named(let value):
                    guard let name = PDFActionNamedName(rawValue: value), name != .none else {
                        throw CodecError.unsupportedAction(title: model.title, type: "Named")
                    }
                    outline.action = PDFActionNamed(name: name)
                case let .resetForm(fields, included):
                    let reset = PDFActionResetForm()
                    reset.fields = fields
                    reset.fieldsIncludedAreCleared = included
                    outline.action = reset
                case .unsupported(let type, _): throw CodecError.unsupportedAction(title: model.title, type: type)
                }
            }
            for (index, child) in model.children.enumerated() {
                outline.insertChild(try build(child), at: index)
            }
            outline.isOpen = model.isOpen
            return outline
        }

        // An empty, attached root is the PDFKit clear operation proven in docs/exploration-report.md.
        let root = PDFOutline()
        for (index, node) in nodes.enumerated() { root.insertChild(try build(node), at: index) }
        objc_setAssociatedObject(root, editedRootKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        document.outlineRoot = root
    }
}
