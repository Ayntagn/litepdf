import AppKit
import ReaderCore

enum AnnotationTool: String, CaseIterable {
    case select, highlight, underline, strikeOut, stickyNote, freeText, rectangle, ellipse, line, arrow, ink

    var kind: AnnotationKind? { AnnotationKind(rawValue: rawValue) }

    init(kind: AnnotationKind) {
        switch kind {
        case .highlight: self = .highlight
        case .underline: self = .underline
        case .strikeOut: self = .strikeOut
        case .stickyNote: self = .stickyNote
        case .freeText: self = .freeText
        case .rectangle: self = .rectangle
        case .ellipse: self = .ellipse
        case .line: self = .line
        case .arrow: self = .arrow
        case .ink: self = .ink
        }
    }

    var title: String {
        switch self {
        case .select: "Select"
        case .highlight: "Highlight"
        case .underline: "Underline"
        case .strikeOut: "Strikethrough"
        case .stickyNote: "Sticky Note"
        case .freeText: "Text Box"
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        case .line: "Line"
        case .arrow: "Arrow"
        case .ink: "Ink"
        }
    }

    var symbolName: String {
        switch self {
        case .select: "cursorarrow"
        case .highlight: "highlighter"
        case .underline: "underline"
        case .strikeOut: "strikethrough"
        case .stickyNote: "note.text"
        case .freeText: "textformat"
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .ink: "pencil.tip"
        }
    }
}

enum AnnotationColor: String, CaseIterable {
    case yellow, green, blue, pink, purple, orange, charcoal

    var title: String { rawValue.capitalized }

    private var rgb: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .yellow: (255, 211, 64)
        case .green: (67, 179, 112)
        case .blue: (62, 133, 223)
        case .pink: (229, 80, 120)
        case .purple: (149, 96, 207)
        case .orange: (237, 138, 51)
        case .charcoal: (54, 61, 71)
        }
    }

    func color(for kind: AnnotationKind) -> RGBAColor {
        let (r, g, b) = rgb
        return RGBAColor(red: r / 255, green: g / 255, blue: b / 255, alpha: kind == .highlight ? 0.55 : 1)
    }

    var nsColor: NSColor { color(for: .rectangle).nsColor }
}

extension RGBAColor {
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
}
