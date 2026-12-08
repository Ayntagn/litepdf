import AppKit
import PDFKitEngine
import ReaderCore

enum AnnotationHandle: CaseIterable {
    case bottomLeft, bottomRight, topLeft, topRight, start, end

    func position(in record: AnnotationRecord) -> CGPoint? {
        let b = record.bounds
        switch self {
        case .bottomLeft: return CGPoint(x: b.minX, y: b.minY)
        case .bottomRight: return CGPoint(x: b.maxX, y: b.minY)
        case .topLeft: return CGPoint(x: b.minX, y: b.maxY)
        case .topRight: return CGPoint(x: b.maxX, y: b.maxY)
        case .start: return record.linePoints.map { b.origin + $0.0 }
        case .end: return record.linePoints.map { b.origin + $0.1 }
        }
    }
}

extension CGPoint {
    fileprivate static func + (left: Self, right: Self) -> Self { Self(x: left.x + right.x, y: left.y + right.y) }
    fileprivate static func - (left: Self, right: Self) -> Self { Self(x: left.x - right.x, y: left.y - right.y) }

    func clamped(to rect: CGRect) -> Self {
        Self(x: min(max(x, rect.minX), rect.maxX), y: min(max(y, rect.minY), rect.maxY))
    }

    func distance(to other: Self) -> CGFloat { hypot(x - other.x, y - other.y) }
}

enum AnnotationGeometry {
    static func handles(for record: AnnotationRecord) -> [AnnotationHandle] {
        switch record.kind {
        case .line, .arrow: [.start, .end]
        case .highlight, .underline, .strikeOut: []
        case .rectangle, .ellipse, .stickyNote, .freeText, .ink: [.bottomLeft, .bottomRight, .topLeft, .topRight]
        }
    }

    static func handle(at point: CGPoint, in record: AnnotationRecord, radius: CGFloat) -> AnnotationHandle? {
        handles(for: record).first { $0.position(in: record).map { $0.distance(to: point) <= radius } ?? false }
    }

    private static func rect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    private static func fitted(_ bounds: CGRect, in page: CGRect) -> CGRect {
        var result = bounds
        result.origin.x = max(page.minX, min(bounds.minX, page.maxX - bounds.width))
        result.origin.y = max(page.minY, min(bounds.minY, page.maxY - bounds.height))
        return result
    }

    static func placement(kind: AnnotationKind, id: String, pageID: PageID, start: CGPoint, end: CGPoint,
                          dragged: Bool, page: CGRect, color: RGBAColor, lineWidth: CGFloat = 2) -> AnnotationRecord? {
        let size: CGSize
        switch kind {
        case .stickyNote: size = CGSize(width: 24, height: 24)
        case .freeText: size = CGSize(width: 180, height: 44)
        case .rectangle, .ellipse, .line, .arrow:
            guard dragged else { return nil }
            size = .zero
        default: return nil
        }
        var bounds = rect(from: start, to: end)
        if kind == .stickyNote || (kind == .freeText && !dragged) {
            bounds = CGRect(x: start.x, y: start.y - size.height,
                            width: min(size.width, page.width), height: min(size.height, page.height))
            bounds = fitted(bounds, in: page)
        } else if kind != .line && kind != .arrow {
            bounds.size.width = max(2, bounds.width)
            bounds.size.height = max(2, bounds.height)
            bounds = fitted(bounds, in: page)
        }
        var record = AnnotationRecord(id: id, pageID: pageID, kind: kind, bounds: bounds, color: color,
                                      lineWidth: lineWidth, fontSize: kind == .freeText ? 14 : nil)
        if kind == .line || kind == .arrow { setLine(from: start, to: end, in: &record) }
        return record
    }

    private static func setLine(from start: CGPoint, to end: CGPoint, in record: inout AnnotationRecord) {
        let padding = strokePadding(for: record)
        record.bounds = rect(from: start, to: end).insetBy(dx: -padding, dy: -padding)
        record.linePoints = (start - record.bounds.origin, end - record.bounds.origin)
    }

    // Quartz enlarges an undersized /Rect when writing the stroked appearance. Include room for
    // its antialiased edge (and arrowhead), keeping the page-space path fixed through width edits.
    private static func strokePadding(for record: AnnotationRecord) -> CGFloat {
        record.kind == .arrow ? ceil(record.lineWidth * 4) + 2 : ceil(record.lineWidth) + 2
    }

    static func setLineWidth(_ width: CGFloat, in record: inout AnnotationRecord) {
        guard width != record.lineWidth else { return }
        record.lineWidth = width
        let old = record.bounds
        let localBounds: CGRect
        switch record.kind {
        case .line, .arrow:
            guard let (a, b) = record.linePoints else { return }
            localBounds = rect(from: a, to: b)
        case .ink:
            guard let paths = record.inkPaths else { return }
            localBounds = paths.joined().reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        default: return
        }
        guard !localBounds.isNull else { return }
        let padding = strokePadding(for: record)
        let required = localBounds.offsetBy(dx: old.minX, dy: old.minY).insetBy(dx: -padding, dy: -padding)
        let bounds = old.union(required)
        guard old != bounds else { return }
        record.bounds = bounds
        let delta = old.origin - bounds.origin
        if let (a, b) = record.linePoints { record.linePoints = (a + delta, b + delta) }
        if let paths = record.inkPaths { record.inkPaths = paths.map { $0.map { $0 + delta } } }
    }

    static func moved(_ record: AnnotationRecord, from start: CGPoint, to end: CGPoint, page: CGRect) -> AnnotationRecord {
        var copy = record
        copy.bounds = fitted(record.bounds.offsetBy(dx: end.x - start.x, dy: end.y - start.y), in: page)
        return copy
    }

    static func resized(_ record: AnnotationRecord, handle: AnnotationHandle, to point: CGPoint) -> AnnotationRecord {
        var copy = record
        if handle == .start || handle == .end {
            guard let (start, end) = record.linePoints else { return record }
            setLine(from: handle == .start ? point : record.bounds.origin + start,
                    to: handle == .end ? point : record.bounds.origin + end, in: &copy)
            return copy
        }
        let b = record.bounds
        let left = handle == .bottomLeft || handle == .topLeft
        let bottom = handle == .bottomLeft || handle == .bottomRight
        let opposite = CGPoint(x: left ? b.maxX : b.minX, y: bottom ? b.maxY : b.minY)
        let corner = CGPoint(x: left ? min(point.x, opposite.x - 2) : max(point.x, opposite.x + 2),
                             y: bottom ? min(point.y, opposite.y - 2) : max(point.y, opposite.y + 2))
        copy.bounds = rect(from: corner, to: opposite)
        if let paths = record.inkPaths, b.width > 0, b.height > 0 {
            copy.inkPaths = paths.map { path in
                path.map { CGPoint(x: $0.x * copy.bounds.width / b.width, y: $0.y * copy.bounds.height / b.height) }
            }
        }
        return copy
    }

    static func contains(_ point: CGPoint, in record: AnnotationRecord, tolerance: CGFloat) -> Bool {
        let b = record.bounds
        let local = point - b.origin
        let radius = max(tolerance, record.lineWidth / 2)
        guard b.insetBy(dx: -radius, dy: -radius).contains(point) else { return false }
        switch record.kind {
        case .line, .arrow:
            guard let (start, end) = record.linePoints else { return b.contains(point) }
            return distance(local, toSegmentFrom: start, to: end) <= radius
        case .ink:
            return record.inkPaths?.contains { path in
                zip(path, path.dropFirst()).contains { distance(local, toSegmentFrom: $0, to: $1) <= radius }
            } ?? b.contains(point)
        case .highlight, .underline, .strikeOut:
            guard let quads = record.quadPoints, !quads.isEmpty else { return b.contains(point) }
            return quads.contains { quad in
                guard quad.count == 4 else { return false }
                let polygon = CGMutablePath()
                polygon.addLines(between: [quad[0], quad[1], quad[3], quad[2]])
                polygon.closeSubpath()
                return polygon.contains(local)
            }
        case .ellipse:
            return CGPath(ellipseIn: b.insetBy(dx: -radius, dy: -radius), transform: nil).contains(point)
        case .rectangle, .freeText, .stickyNote: return b.contains(point)
        }
    }

    private static func distance(_ point: CGPoint, toSegmentFrom a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return point.distance(to: a) }
        let t = min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return point.distance(to: CGPoint(x: a.x + t * dx, y: a.y + t * dy))
    }
}

/// A midpoint spline extends incrementally during the drag. PDF InkList stores its flattened vertices.
final class InkStroke {
    private let curve = NSBezierPath()
    private var last: CGPoint

    init(at point: CGPoint) {
        last = point
        curve.move(to: point)
        curve.lineCapStyle = .round
        curve.lineJoinStyle = .round
    }

    func append(_ point: CGPoint) {
        guard point != last else { return }
        let from = curve.currentPoint
        let midpoint = CGPoint(x: (last.x + point.x) / 2, y: (last.y + point.y) / 2)
        // Represent the quadratic (from, last, midpoint) with equivalent cubic control points.
        curve.curve(to: midpoint,
                    controlPoint1: CGPoint(x: (from.x + 2 * last.x) / 3, y: (from.y + 2 * last.y) / 3),
                    controlPoint2: CGPoint(x: (midpoint.x + 2 * last.x) / 3, y: (midpoint.y + 2 * last.y) / 3))
        last = point
    }

    func draw(color: NSColor, width: CGFloat) {
        color.setStroke()
        curve.lineWidth = width
        curve.stroke()
        let tail = NSBezierPath()
        tail.lineWidth = width
        tail.lineCapStyle = .round
        tail.move(to: curve.currentPoint)
        tail.line(to: last)
        tail.stroke()
    }

    func finish(id: String, pageID: PageID, color: RGBAColor, width: CGFloat) -> AnnotationRecord {
        curve.line(to: last)
        let paths = PDFAnnotationCodec.flattenedPolylines(from: curve)
        let padding = ceil(width) + 2
        let bounds = curve.bounds.insetBy(dx: -padding, dy: -padding)
        return AnnotationRecord(id: id, pageID: pageID, kind: .ink, bounds: bounds, color: color,
                                inkPaths: paths.map { $0.map { $0 - bounds.origin } }, lineWidth: width)
    }
}
