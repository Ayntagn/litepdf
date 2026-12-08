import AppKit
import CoreGraphics
import ReaderCore

enum EraserMode: Int, CaseIterable {
    case object = 0
    case partial = 1

    var title: String {
        switch self {
        case .object: "Object"
        case .partial: "Partial"
        }
    }

    var toggled: Self { self == .object ? .partial : .object }
}

enum EraserSize: Int, CaseIterable {
    case small = 0
    case medium = 1
    case large = 2

    var screenRadius: CGFloat {
        switch self {
        case .small: 6
        case .medium: 12
        case .large: 20
        }
    }

    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }
}

/// Geometry primitives for sweeping capsule hit-testing and clean Ink polyline splitting.
enum EraserGeometry {
    static func eraserCursor(diameter: CGFloat) -> NSCursor {
        let clamped = max(12, min(44, diameter))
        let size = clamped + 6
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3))
            NSColor.white.withAlphaComponent(0.92).setStroke()
            ring.lineWidth = 2.6
            ring.stroke()
            NSColor.black.withAlphaComponent(0.75).setStroke()
            ring.lineWidth = 1.1
            ring.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size / 2, y: size / 2))
    }

    static func intersectsCapsule(
        from p0: CGPoint, to p1: CGPoint, radius: CGFloat, record: AnnotationRecord, isClick: Bool
    ) -> Bool {
        let strokeBonus: CGFloat = [.ink, .line, .arrow, .rectangle, .ellipse].contains(record.kind)
            ? record.lineWidth / 2 : 0
        let r = max(0.5, radius + strokeBonus)
        let capRect = CGRect(
            x: min(p0.x, p1.x) - r, y: min(p0.y, p1.y) - r,
            width: abs(p1.x - p0.x) + r * 2, height: abs(p1.y - p0.y) + r * 2
        )
        guard record.bounds.intersects(capRect) else { return false }

        let origin = record.bounds.origin
        let lp0 = CGPoint(x: p0.x - origin.x, y: p0.y - origin.y)
        let lp1 = CGPoint(x: p1.x - origin.x, y: p1.y - origin.y)

        switch record.kind {
        case .ink:
            guard let paths = record.inkPaths else { return false }
            return paths.contains { stroke in
                if stroke.count == 1 {
                    return pointToSegmentDistance(stroke[0], lp0, lp1) <= r
                }
                return zip(stroke, stroke.dropFirst()).contains { a, b in
                    segmentToSegmentDistance(lp0, lp1, a, b) <= r
                }
            }
        case .line, .arrow:
            guard let (a, b) = record.linePoints else { return true }
            return segmentToSegmentDistance(lp0, lp1, a, b) <= r
        case .highlight, .underline, .strikeOut:
            let quads = record.quadPoints ?? []
            if quads.isEmpty {
                return segmentToRectDistance(p0, p1, record.bounds) <= r
            }
            return quads.contains { quad in
                let xs = quad.map(\.x), ys = quad.map(\.y)
                guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return false }
                let rect = CGRect(x: x0 + origin.x, y: y0 + origin.y, width: x1 - x0, height: y1 - y0)
                return segmentToRectDistance(p0, p1, rect) <= r
            }
        case .rectangle:
            if isClick {
                return segmentToRectDistance(p0, p1, record.bounds) <= r
            }
            // During drag sweep, require touching the stroked border so sweeping inside a large box
            // does not accidentally delete the entire enclosing rectangle.
            return distanceToRectPerimeter(p0, p1, record.bounds) <= r
        case .ellipse:
            if isClick {
                return AnnotationGeometry.contains(p1, in: record, tolerance: r)
            }
            let b = record.bounds
            let cx = b.midX, cy = b.midY, rx = b.width / 2, ry = b.height / 2
            guard rx > 0, ry > 0 else { return false }
            let steps = 48
            var prev = CGPoint(x: cx + rx, y: cy)
            for i in 1...steps {
                let angle = CGFloat(i) * (2 * .pi / CGFloat(steps))
                let next = CGPoint(x: cx + cos(angle) * rx, y: cy + sin(angle) * ry)
                if segmentToSegmentDistance(p0, p1, prev, next) <= r { return true }
                prev = next
            }
            return false
        case .stickyNote, .freeText:
            return segmentToRectDistance(p0, p1, record.bounds) <= r
        }
    }

    /// Splits an Ink annotation's polylines around the eraser capsule `(p0, p1, radius)`.
    /// Returns `nil` when all strokes have been erased, or an updated `AnnotationRecord` retaining the same ID.
    static func splitInk(
        _ record: AnnotationRecord, along p0: CGPoint, to p1: CGPoint, radius: CGFloat
    ) -> AnnotationRecord? {
        guard record.kind == .ink, let localStrokes = record.inkPaths, !localStrokes.isEmpty else { return record }
        let r = max(0.5, radius + record.lineWidth / 2)
        let origin = record.bounds.origin
        let capRect = CGRect(
            x: min(p0.x, p1.x) - r, y: min(p0.y, p1.y) - r,
            width: abs(p1.x - p0.x) + r * 2, height: abs(p1.y - p0.y) + r * 2
        )
        let minFragmentLength = max(record.lineWidth, 2.0)

        var survivingPageStrokes: [[CGPoint]] = []
        var anyModified = false

        for localStroke in localStrokes {
            let pageStroke = localStroke.map { CGPoint(x: $0.x + origin.x, y: $0.y + origin.y) }
            guard pageStroke.count >= 2 else {
                if let only = pageStroke.first, pointToSegmentDistance(only, p0, p1) <= r {
                    anyModified = true
                } else if !pageStroke.isEmpty {
                    survivingPageStrokes.append(pageStroke)
                }
                continue
            }

            // Densify only segments whose bounding box intersects the capsule.
            var sampled: [CGPoint] = [pageStroke[0]]
            let stepMax = max(r * 0.45, 1.0)
            for i in 0..<(pageStroke.count - 1) {
                let a = pageStroke[i], b = pageStroke[i + 1]
                let segRect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                     width: abs(b.x - a.x), height: abs(b.y - a.y))
                if segRect.intersects(capRect) {
                    let dist = hypot(b.x - a.x, b.y - a.y)
                    let steps = max(1, Int(ceil(dist / stepMax)))
                    for s in 1...steps {
                        let t = CGFloat(s) / CGFloat(steps)
                        sampled.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                    }
                } else {
                    sampled.append(b)
                }
            }

            // Partition into contiguous outside runs.
            var currentRun: [CGPoint] = []
            var hitInStroke = false
            for pt in sampled {
                let inside = pointToSegmentDistance(pt, p0, p1) <= r
                if inside {
                    hitInStroke = true
                    if currentRun.count >= 2, polylineLength(currentRun) >= minFragmentLength {
                        survivingPageStrokes.append(currentRun)
                    }
                    currentRun.removeAll(keepingCapacity: true)
                } else {
                    currentRun.append(pt)
                }
            }
            if currentRun.count >= 2, polylineLength(currentRun) >= minFragmentLength {
                survivingPageStrokes.append(currentRun)
            }
            if hitInStroke { anyModified = true }
        }

        if !anyModified { return record }
        guard !survivingPageStrokes.isEmpty else { return nil }

        let rawBounds = survivingPageStrokes.joined().reduce(CGRect.null) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
        guard !rawBounds.isNull else { return nil }
        let padding = ceil(record.lineWidth) + 2
        let newBounds = rawBounds.insetBy(dx: -padding, dy: -padding)
        let newLocal = survivingPageStrokes.map { stroke in
            stroke.map { CGPoint(x: $0.x - newBounds.minX, y: $0.y - newBounds.minY) }
        }
        var updated = record
        updated.bounds = newBounds
        updated.inkPaths = newLocal
        updated.modificationDate = Date()
        return updated
    }

    // MARK: - Math Primitives

    private static func polylineLength(_ pts: [CGPoint]) -> CGFloat {
        zip(pts, pts.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    static func pointToSegmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let vx = b.x - a.x, vy = b.y - a.y
        let lenSq = vx * vx + vy * vy
        guard lenSq > 1e-12 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / lenSq))
        return hypot(p.x - (a.x + vx * t), p.y - (a.y + vy * t))
    }

    static func segmentToSegmentDistance(_ a0: CGPoint, _ a1: CGPoint, _ b0: CGPoint, _ b1: CGPoint) -> CGFloat {
        if segmentsIntersect(a0, a1, b0, b1) { return 0 }
        return min(
            min(pointToSegmentDistance(a0, b0, b1), pointToSegmentDistance(a1, b0, b1)),
            min(pointToSegmentDistance(b0, a0, a1), pointToSegmentDistance(b1, a0, a1))
        )
    }

    private static func segmentsIntersect(_ a0: CGPoint, _ a1: CGPoint, _ b0: CGPoint, _ b1: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ u: CGPoint, _ v: CGPoint) -> CGFloat {
            (u.x - o.x) * (v.y - o.y) - (u.y - o.y) * (v.x - o.x)
        }
        let d1 = cross(a0, a1, b0), d2 = cross(a0, a1, b1)
        let d3 = cross(b0, b1, a0), d4 = cross(b0, b1, a1)
        if ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0)) {
            return true
        }
        return false
    }

    private static func distanceToRectPerimeter(_ p0: CGPoint, _ p1: CGPoint, _ r: CGRect) -> CGFloat {
        let bl = CGPoint(x: r.minX, y: r.minY), br = CGPoint(x: r.maxX, y: r.minY)
        let tl = CGPoint(x: r.minX, y: r.maxY), tr = CGPoint(x: r.maxX, y: r.maxY)
        return min(
            min(segmentToSegmentDistance(p0, p1, bl, br), segmentToSegmentDistance(p0, p1, br, tr)),
            min(segmentToSegmentDistance(p0, p1, tr, tl), segmentToSegmentDistance(p0, p1, tl, bl))
        )
    }

    private static func segmentToRectDistance(_ p0: CGPoint, _ p1: CGPoint, _ r: CGRect) -> CGFloat {
        if r.contains(p0) || r.contains(p1) { return 0 }
        return distanceToRectPerimeter(p0, p1, r)
    }
}
