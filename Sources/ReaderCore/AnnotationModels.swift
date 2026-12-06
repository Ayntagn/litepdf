import CoreGraphics
import Foundation

public struct RGBAColor: Codable, Equatable, Sendable {
    public var red: CGFloat
    public var green: CGFloat
    public var blue: CGFloat
    public var alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public func isClose(to other: Self, tolerance: CGFloat = 1.0 / 255.0) -> Bool {
        abs(red - other.red) <= tolerance && abs(green - other.green) <= tolerance
            && abs(blue - other.blue) <= tolerance && abs(alpha - other.alpha) <= tolerance
    }
}

public enum AnnotationKind: String, CaseIterable, Codable, Sendable {
    case highlight, underline, strikeOut, stickyNote, freeText, rectangle, ellipse, line, arrow, ink
}

public struct AnnotationRecord: Identifiable, Equatable, Codable, Sendable {
    /// PDF /NM identifies an annotation within its page; two pages may reuse the same name.
    public struct Reference: Hashable, Sendable {
        public let pageID: PageID
        public let id: String
    }

    public var reference: Reference { Reference(pageID: pageID, id: id) }
    public let id: String
    public var pageID: PageID
    public var kind: AnnotationKind
    public var bounds: CGRect
    public var color: RGBAColor
    public var contents: String
    /// All quad, line and ink vertices use the annotation's bounds origin.
    public var quadPoints: [[CGPoint]]?
    public var linePoints: (CGPoint, CGPoint)? {
        get { endpoints.map { ($0.start, $0.end) } }
        set { endpoints = newValue.map { Endpoints(start: $0.0, end: $0.1) } }
    }
    public var inkPaths: [[CGPoint]]?
    public var lineWidth: CGFloat
    public var fontSize: CGFloat?
    public var modificationDate: Date?

    private struct Endpoints: Codable, Equatable, Sendable {
        var start: CGPoint
        var end: CGPoint
    }
    private var endpoints: Endpoints?
    private enum CodingKeys: String, CodingKey {
        case id, pageID, kind, bounds, color, contents, quadPoints, inkPaths, lineWidth, fontSize, modificationDate
        case endpoints = "linePoints"
    }

    public init(
        id: String = UUID().uuidString, pageID: PageID, kind: AnnotationKind, bounds: CGRect,
        color: RGBAColor, contents: String = "", quadPoints: [[CGPoint]]? = nil,
        linePoints: (CGPoint, CGPoint)? = nil, inkPaths: [[CGPoint]]? = nil,
        lineWidth: CGFloat = 1, fontSize: CGFloat? = nil, modificationDate: Date? = nil
    ) {
        self.id = id
        self.pageID = pageID
        self.kind = kind
        self.bounds = bounds
        self.color = color
        self.contents = contents
        self.quadPoints = quadPoints
        self.endpoints = linePoints.map { Endpoints(start: $0.0, end: $0.1) }
        self.inkPaths = inkPaths
        self.lineWidth = lineWidth
        self.fontSize = fontSize
        self.modificationDate = modificationDate
    }
}
