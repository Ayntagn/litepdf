import CoreGraphics
import Foundation

public struct SearchHit: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let pageID: PageID
    public let pageIndex: Int
    public let snippet: String
    public let matchBounds: CGRect
    public let matchText: String
    /// Page-local UTF-16 range supplied by the native selection.
    public let matchRange: NSRange?

    public init(
        id: UUID = UUID(), pageID: PageID, pageIndex: Int, snippet: String,
        matchBounds: CGRect, matchText: String, matchRange: NSRange? = nil
    ) {
        self.id = id
        self.pageID = pageID
        self.pageIndex = pageIndex
        self.snippet = snippet
        self.matchBounds = matchBounds
        self.matchText = matchText
        self.matchRange = matchRange
    }
}
