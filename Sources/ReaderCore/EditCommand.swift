import Foundation

public typealias DocumentRevision = UInt64

/// A link's position among the Link annotations on its source page survives page copying.
public struct PageLink: Equatable, Sendable {
    public let source: PageID
    public let ordinal: Int
    public let destination: PageAnchor

    public init(source: PageID, ordinal: Int, destination: PageAnchor) {
        self.source = source
        self.ordinal = ordinal
        self.destination = destination
    }
}

/// A one-page PDF and its logical state allow a deleted page to be reinserted at its original index.
public struct PageSnapshot: Equatable, Sendable {
    public let id: PageID
    public let index: Int
    public let data: Data
    public let annotations: [AnnotationRecord]
    public let links: [PageLink]
    /// Insertion restores this tree. An ordinary insertion supplies the current tree here and below.
    public let outlineBeforeRemoval: [OutlineNode]
    /// Deletion installs this tree, with affected destinations adjusted.
    public let outlineAfterRemoval: [OutlineNode]

    public init(
        id: PageID, index: Int, data: Data, annotations: [AnnotationRecord] = [],
        outlineBeforeRemoval: [OutlineNode] = [], outlineAfterRemoval: [OutlineNode] = [], links: [PageLink] = []
    ) {
        self.id = id
        self.index = index
        self.data = data
        self.annotations = annotations
        self.links = links
        self.outlineBeforeRemoval = outlineBeforeRemoval
        self.outlineAfterRemoval = outlineAfterRemoval
    }
}

public enum EditCommand: Equatable, Sendable {
    case replaceOutline(before: [OutlineNode], after: [OutlineNode])
    case addAnnotation(AnnotationRecord)
    case updateAnnotation(before: AnnotationRecord, after: AnnotationRecord)
    case removeAnnotation(AnnotationRecord)
    case rotatePage(id: PageID, before: Int, after: Int)
    case deletePage(PageSnapshot)
    case reorderPages(before: [PageID], after: [PageID])
    case insertPage(PageSnapshot)

    public var inverse: Self {
        switch self {
        case let .replaceOutline(before, after): .replaceOutline(before: after, after: before)
        case let .addAnnotation(record): .removeAnnotation(record)
        case let .updateAnnotation(before, after): .updateAnnotation(before: after, after: before)
        case let .removeAnnotation(record): .addAnnotation(record)
        case let .rotatePage(id, before, after): .rotatePage(id: id, before: after, after: before)
        case let .deletePage(page): .insertPage(page)
        case let .reorderPages(before, after): .reorderPages(before: after, after: before)
        case let .insertPage(page): .deletePage(page)
        }
    }
}

public struct RevisionedEdit: Equatable, Sendable {
    public let revision: DocumentRevision
    public let command: EditCommand
    /// Stacking position among native page annotations, excluding companion popups.
    public let annotationIndex: Int?

    public init(revision: DocumentRevision, command: EditCommand, annotationIndex: Int? = nil) {
        self.revision = revision
        self.command = command
        self.annotationIndex = annotationIndex
    }
}
