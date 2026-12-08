import CoreGraphics
import Foundation
import PDFKit
import ReaderCore

/// Computes the quoted page text under a markup annotation's quadPoints on demand,
/// avoiding writing excerpt text into PDF `/Contents` (which triggers PDFKit's yellow note bubble).
public enum MarkupExcerpt {
    public static func text(for record: AnnotationRecord, on page: PDFPage) -> String {
        guard [.highlight, .underline, .strikeOut].contains(record.kind) else { return "" }
        return text(quadPoints: record.quadPoints, bounds: record.bounds, on: page)
    }

    public static func text(quadPoints: [[CGPoint]]?, bounds: CGRect, on page: PDFPage) -> String {
        let quads = quadPoints ?? []
        let lines: [String]
        if !quads.isEmpty {
            lines = quads.compactMap { quad -> String? in
                let xs = quad.map(\.x), ys = quad.map(\.y)
                guard let x0 = xs.min(), let x1 = xs.max(),
                      let y0 = ys.min(), let y1 = ys.max() else { return nil }
                var rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                    .offsetBy(dx: bounds.minX, dy: bounds.minY)
                // Inset vertically to avoid grabbing adjacent CJK lines with tall line boxes.
                let dy = min(rect.height * 0.22, max(0, (rect.height - 2) / 2))
                let dx = min(0.5, max(0, (rect.width - 2) / 2))
                rect = rect.insetBy(dx: dx, dy: dy)
                guard !rect.isEmpty else { return nil }
                let s = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                return s?.isEmpty == false ? s : nil
            }
        } else {
            let dy = min(bounds.height * 0.22, max(0, (bounds.height - 2) / 2))
            let rect = bounds.insetBy(dx: 0, dy: dy)
            let s = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            lines = s.flatMap { $0.isEmpty ? nil : [$0] } ?? []
        }
        return lines.joined(separator: "\n")
    }

    public static func normalizedForComparison(_ string: String) -> String {
        string.precomposedStringWithCompatibilityMapping
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
    }
}
