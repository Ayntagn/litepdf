import AppKit
import PDFKit
import ReaderCore

/// Floating frosted-glass quick-action pill positioned directly above (or below) a native text selection.
/// Hosted on `InteractivePDFView` (outside `documentView`) so it stays un-inverted in Night theme.
@MainActor
final class SelectionQuickBarView: NSView {
    var onHighlight: ((AnnotationColor) -> Void)?
    var onUnderline: (() -> Void)?
    var onStrikeOut: (() -> Void)?
    var onStickyNote: (() -> Void)?
    var onCopy: (() -> Void)?
    var onBookmark: (() -> Void)?

    private let effect = NSVisualEffectView()
    private let quickColors: [AnnotationColor] = [.yellow, .green, .blue, .pink]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)

        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 9
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.75
        effect.layer?.borderColor = NSColor.separatorColor.cgColor
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)

        for color in quickColors {
            let dot = QuickColorButton(color: color)
            dot.target = self
            dot.action = #selector(colorClicked(_:))
            stack.addArrangedSubview(dot)
        }

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 16).isActive = true
        stack.addArrangedSubview(sep)

        let actions: [(String, String, Selector)] = [
            ("Underline", "underline", #selector(underlineClicked)),
            ("Strikethrough", "strikethrough", #selector(strikeClicked)),
            ("Add Sticky Note", "note.text", #selector(noteClicked)),
            ("Copy", "doc.on.doc", #selector(copyClicked)),
            ("Add Bookmark", "bookmark", #selector(bookmarkClicked))
        ]
        for (title, symbol, action) in actions {
            let btn = NSButton(title: "", target: self, action: action)
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            btn.imagePosition = .imageOnly
            btn.bezelStyle = .accessoryBarAction
            btn.controlSize = .small
            btn.toolTip = title
            btn.setAccessibilityLabel(title)
            btn.widthAnchor.constraint(equalToConstant: 24).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
            stack.addArrangedSubview(btn)
        }

        NSLayoutConstraint.activate([
            effect.topAnchor.constraint(equalTo: topAnchor),
            effect.bottomAnchor.constraint(equalTo: bottomAnchor),
            effect.leadingAnchor.constraint(equalTo: leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor)
        ])

        isHidden = true
        setFrameSize(fittingSize)
    }

    required init?(coder: NSCoder) { nil }

    func reposition(for selection: PDFSelection?, in pdfView: InteractivePDFView) {
        guard pdfView.tool == .select, !pdfView.isPanMode,
              let selection, selection.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              let firstPage = selection.pages.first else {
            isHidden = true
            return
        }
        let firstBounds = selection.bounds(for: firstPage)
        guard !firstBounds.isEmpty, !firstBounds.isInfinite else {
            isHidden = true
            return
        }
        let rectInView = pdfView.convert(firstBounds, from: firstPage)
        guard rectInView.intersects(pdfView.bounds) else {
            isHidden = true
            return
        }
        let size = fittingSize
        let margin: CGFloat = 8
        let minX = max(10, min(rectInView.midX - size.width / 2, pdfView.bounds.width - size.width - 10))
        // Place above selection by default; flip below if near top edge.
        let preferredY: CGFloat
        if pdfView.isFlipped {
            let above = rectInView.minY - size.height - margin
            preferredY = above >= 8 ? above : min(pdfView.bounds.height - size.height - 8, rectInView.maxY + margin)
        } else {
            let above = rectInView.maxY + margin
            preferredY = (above + size.height <= pdfView.bounds.height - 8)
                ? above
                : max(8, rectInView.minY - size.height - margin)
        }
        frame = NSRect(x: minX.rounded(), y: preferredY.rounded(), width: size.width, height: size.height)
        isHidden = false
    }

    @objc private func colorClicked(_ sender: QuickColorButton) { onHighlight?(sender.annotationColor) }
    @objc private func underlineClicked() { onUnderline?() }
    @objc private func strikeClicked() { onStrikeOut?() }
    @objc private func noteClicked() { onStickyNote?() }
    @objc private func copyClicked() { onCopy?() }
    @objc private func bookmarkClicked() { onBookmark?() }
}

private final class QuickColorButton: NSButton {
    let annotationColor: AnnotationColor

    init(color: AnnotationColor) {
        self.annotationColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        isBordered = false
        title = ""
        toolTip = "Highlight \(color.title)"
        setAccessibilityLabel("Highlight \(color.title)")
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 18).isActive = true
        heightAnchor.constraint(equalToConstant: 18).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 2.5, dy: 2.5))
        annotationColor.nsColor.setFill()
        circle.fill()
        NSColor.black.withAlphaComponent(0.20).setStroke()
        circle.lineWidth = 0.75
        circle.stroke()
    }
}
