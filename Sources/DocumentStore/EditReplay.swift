import PDFKit
import PDFKitEngine
import ReaderCore

/// The UI and the save worker replay exactly the same native mutations on different PDFDocuments.
enum EditReplay {
    static func apply(_ command: EditCommand, to identities: PageIdentityTable, annotationIndex: Int? = nil) throws {
        let document = identities.document
        let mutator = PDFPageMutator(identities: identities)

        func page(_ id: PageID) throws -> PDFPage {
            guard let page = identities.page(for: id) else { throw PDFPageEditError.unknownPage }
            return page
        }

        switch command {
        case let .replaceOutline(before, after):
            try validateOutline(after, pageIDs: Set(identities.pageIDs))
            try PDFOutlineCodec.write(after, to: document, identities: identities, replacing: before)
        case let .addAnnotation(record):
            try PDFAnnotationCodec.add(record, to: page(record.pageID), at: annotationIndex)
        case let .updateAnnotation(before, after):
            guard before.id == after.id, before.pageID == after.pageID else {
                throw DocumentStoreError.invalidEdit("An annotation update must retain its ID and page.")
            }
            try PDFAnnotationCodec.update(after, on: page(after.pageID))
        case let .removeAnnotation(record):
            try PDFAnnotationCodec.remove(id: record.id, from: page(record.pageID))
        case let .rotatePage(id, before, after):
            let target = try page(id)
            let from = normalizedRotation(before), to = normalizedRotation(after)
            guard normalizedRotation(target.rotation) == from else { throw DocumentStoreError.staleEdit }
            switch (to - from + 360) % 360 {
            case 90: try mutator.rotate(id, by: 90)
            case 270: try mutator.rotate(id, by: -90)
            default: throw PDFPageEditError.invalidRotation
            }
        case let .reorderPages(before, after):
            guard before == identities.pageIDs else { throw DocumentStoreError.staleEdit }
            try mutator.reorder(after)
        case let .deletePage(snapshot):
            guard identities.id(at: snapshot.index) == snapshot.id else { throw DocumentStoreError.staleEdit }
            let links = try PDFPageLinkBindings(snapshot.links, source: identities.page(for:), target: { _ in nil })
            let outlineChanged = snapshot.outlineBeforeRemoval != snapshot.outlineAfterRemoval
            if outlineChanged {
                try validateOutline(snapshot.outlineAfterRemoval, pageIDs: Set(identities.pageIDs).subtracting([snapshot.id]))
                // Replace stale destinations while their source page still exists.
                try PDFOutlineCodec.write(snapshot.outlineAfterRemoval, to: document, identities: identities,
                                          replacing: snapshot.outlineBeforeRemoval)
            }
            links.apply()
            try mutator.delete(snapshot.id)
        case let .insertPage(snapshot):
            guard let source = PDFDocument(data: snapshot.data), source.pageCount == 1,
                  let first = source.page(at: 0), snapshot.annotations.allSatisfy({ $0.pageID == snapshot.id }) else {
                throw DocumentStoreError.invalidEdit("An inserted page requires a one-page PDF snapshot.")
            }
            let outlineChanged = snapshot.outlineBeforeRemoval != snapshot.outlineAfterRemoval
            if outlineChanged {
                try validateOutline(snapshot.outlineBeforeRemoval, pageIDs: Set(identities.pageIDs).union([snapshot.id]))
            }
            try SaveValidation.bind(snapshot.annotations, to: first)
            // A one-page PDF representation can discard slash-prefixed text during serialization.
            for record in snapshot.annotations {
                if let native = PDFAnnotationCodec.nativeAnnotation(id: record.id, on: first),
                   (native.contents ?? "") != record.contents {
                    native.contents = record.contents
                }
            }
            try mutator.insert(first, id: snapshot.id, at: snapshot.index)
            do {
                guard snapshot.links.allSatisfy({ identities.index(of: $0.destination.pageID) != nil }) else {
                    throw PDFPageEditError.unknownPage
                }
                let links = try PDFPageLinkBindings(snapshot.links, source: identities.page(for:), target: identities.page(for:))
                if outlineChanged {
                    try PDFOutlineCodec.write(snapshot.outlineBeforeRemoval, to: document, identities: identities,
                                              replacing: snapshot.outlineAfterRemoval)
                }
                links.apply()
            } catch {
                try mutator.delete(snapshot.id)
                throw error
            }
        }
    }

    private static func normalizedRotation(_ value: Int) -> Int { (value % 360 + 360) % 360 }

    private static func validateOutline(_ nodes: [OutlineNode], pageIDs: Set<PageID>) throws {
        var seen = Set<UUID>()
        for node in nodes.flattened() {
            guard seen.insert(node.id).inserted else { throw OutlineEditError.duplicateID(node.id) }
            if let anchor = node.anchor, !pageIDs.contains(anchor.pageID) { throw PDFPageEditError.unknownPage }
        }
    }
}

extension EditCommand {
    var changesOutline: Bool {
        switch self {
        case .replaceOutline: true
        case .deletePage(let page), .insertPage(let page): page.outlineBeforeRemoval != page.outlineAfterRemoval
        default: false
        }
    }

    var changesPageOrder: Bool {
        switch self {
        case .deletePage, .insertPage, .reorderPages: true
        default: false
        }
    }

    var needsStructuralWrite: Bool {
        switch self {
        case .addAnnotation(let record), .updateAnnotation(_, let record):
            record.kind == .freeText || record.contents.hasPrefix("/")
        default:
            changesOutline || changesPageOrder
        }
    }

    var actionName: String {
        switch self {
        case .replaceOutline: "Edit Bookmarks"
        case .addAnnotation: "Add Annotation"
        case .updateAnnotation: "Edit Annotation"
        case .removeAnnotation: "Remove Annotation"
        case .rotatePage: "Rotate Page"
        case .deletePage: "Delete Page"
        case .reorderPages: "Reorder Pages"
        case .insertPage: "Insert Page"
        }
    }
}
