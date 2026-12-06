import CoreGraphics
import Foundation

public struct PageAnchor: Equatable, Codable, Sendable {
    public var pageID: PageID
    public var point: CGPoint?
    public var zoom: CGFloat?

    public init(pageID: PageID, point: CGPoint? = nil, zoom: CGFloat? = nil) {
        self.pageID = pageID
        self.point = point
        self.zoom = zoom
    }
}
