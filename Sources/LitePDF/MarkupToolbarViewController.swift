import AppKit
import ReaderCore

/// Native macOS Preview-style collapsible secondary Markup toolbar attached to the window titlebar.
/// Provides one-click access to all annotation tools, Eraser modes/sizes, inline color swatches, and stroke widths.
@MainActor
final class MarkupToolbarViewController: NSTitlebarAccessoryViewController {
    var onSelectTool: ((AnnotationTool) -> Void)?
    var onTogglePan: (() -> Void)?
    var onSelectColor: ((AnnotationColor) -> Void)?
    var onSelectStrokeWidth: ((CGFloat) -> Void)?
    var onSelectEraserMode: ((EraserMode) -> Void)?
    var onSelectEraserSize: ((EraserSize) -> Void)?
    var onDone: (() -> Void)?

    private var toolButtons: [AnnotationTool: NSButton] = [:]
    private var panButton: NSButton!
    private var shapeButton: NSPopUpButton!
    private var colorSwatches: [AnnotationColor: ColorSwatchButton] = [:]
    private let colorGroup = NSStackView()
    private let strokeGroup = NSStackView()
    private let strokePicker = NSSegmentedControl()
    private let eraserGroup = NSStackView()
    private let eraserModePicker = NSSegmentedControl(labels: ["Object", "Partial"], trackingMode: .selectOne, target: nil, action: nil)
    private let eraserSizePicker = NSSegmentedControl(labels: ["S", "M", "L"], trackingMode: .selectOne, target: nil, action: nil)
    private var activeShape: AnnotationTool = .rectangle

    private let shapeTools: [AnnotationTool] = [.rectangle, .ellipse, .line, .arrow]
    private let strokeWidths: [CGFloat] = [1, 2, 4]

    override func loadView() {
        layoutAttribute = .bottom
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 920, height: 38))
        container.autoresizingMask = [.width]
        view = container

        let topBorder = NSBox()
        topBorder.boxType = .separator
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(topBorder)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: container.topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 1),
            stack.topAnchor.constraint(equalTo: topBorder.bottomAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        func makeToolButton(_ tool: AnnotationTool, tooltip: String? = nil) -> NSButton {
            let btn = NSButton(title: "", target: self, action: #selector(toolButtonClicked(_:)))
            btn.image = NSImage(systemSymbolName: tool.symbolName, accessibilityDescription: tool.title)
            btn.imagePosition = .imageOnly
            btn.bezelStyle = .accessoryBarAction
            btn.setButtonType(.pushOnPushOff)
            btn.controlSize = .regular
            btn.tag = AnnotationTool.allCases.firstIndex(of: tool) ?? 0
            btn.toolTip = tooltip ?? tool.title
            btn.setAccessibilityLabel(tool.title)
            btn.widthAnchor.constraint(equalToConstant: 28).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
            toolButtons[tool] = btn
            return btn
        }

        func separator() -> NSView {
            let box = NSBox()
            box.boxType = .separator
            box.translatesAutoresizingMaskIntoConstraints = false
            box.widthAnchor.constraint(equalToConstant: 1).isActive = true
            box.heightAnchor.constraint(equalToConstant: 18).isActive = true
            return box
        }

        // Pointer & Hand
        stack.addArrangedSubview(makeToolButton(.select, tooltip: "Select (Esc)"))
        panButton = NSButton(title: "", target: self, action: #selector(panButtonClicked))
        panButton.image = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: "Hand Tool")
        panButton.imagePosition = .imageOnly
        panButton.bezelStyle = .accessoryBarAction
        panButton.setButtonType(.pushOnPushOff)
        panButton.toolTip = "Hand Tool (H)"
        panButton.setAccessibilityLabel("Hand Tool")
        panButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        panButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        stack.addArrangedSubview(panButton)
        stack.addArrangedSubview(separator())

        // Markups
        stack.addArrangedSubview(makeToolButton(.highlight, tooltip: "Highlight (⌃⌘H)"))
        stack.addArrangedSubview(makeToolButton(.underline, tooltip: "Underline (⌃⌘U)"))
        stack.addArrangedSubview(makeToolButton(.strikeOut, tooltip: "Strikethrough (⌃⌘K)"))
        stack.addArrangedSubview(separator())

        // Ink & Eraser
        stack.addArrangedSubview(makeToolButton(.ink, tooltip: "Freehand Ink (⌃⌘I)"))
        stack.addArrangedSubview(makeToolButton(.eraser, tooltip: "Eraser (E / ⌃⌘X)"))
        stack.addArrangedSubview(separator())

        // Shapes popup + Notes/Text
        shapeButton = NSPopUpButton(frame: .zero, pullsDown: true)
        shapeButton.bezelStyle = .accessoryBarAction
        shapeButton.controlSize = .regular
        shapeButton.toolTip = "Shapes (Rectangle, Ellipse, Line, Arrow)"
        shapeButton.setAccessibilityLabel("Shapes")
        let shapeMenu = NSMenu(title: "Shapes")
        let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        header.image = NSImage(systemSymbolName: activeShape.symbolName, accessibilityDescription: activeShape.title)
        shapeMenu.addItem(header)
        for s in shapeTools {
            let item = shapeMenu.addItem(withTitle: s.title, action: #selector(shapeItemPicked(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: s.symbolName, accessibilityDescription: s.title)
            item.target = self
            item.tag = AnnotationTool.allCases.firstIndex(of: s) ?? 0
        }
        shapeButton.menu = shapeMenu
        shapeButton.widthAnchor.constraint(equalToConstant: 42).isActive = true
        stack.addArrangedSubview(shapeButton)
        stack.addArrangedSubview(makeToolButton(.stickyNote, tooltip: "Sticky Note (⌃⌘N)"))
        stack.addArrangedSubview(makeToolButton(.freeText, tooltip: "Text Box (⌃⌘T)"))
        stack.addArrangedSubview(separator())

        // Inline Color Swatches
        colorGroup.orientation = .horizontal
        colorGroup.spacing = 4
        for color in AnnotationColor.allCases {
            let swatch = ColorSwatchButton(color: color)
            swatch.target = self
            swatch.action = #selector(colorSwatchClicked(_:))
            colorSwatches[color] = swatch
            colorGroup.addArrangedSubview(swatch)
        }
        stack.addArrangedSubview(colorGroup)

        // Inline Stroke Width Picker (Ink & Shapes)
        strokeGroup.orientation = .horizontal
        strokeGroup.spacing = 4
        strokePicker.segmentCount = strokeWidths.count
        strokePicker.trackingMode = .selectOne
        strokePicker.controlSize = .small
        for (i, w) in strokeWidths.enumerated() {
            strokePicker.setLabel("\(Int(w))pt", forSegment: i)
            strokePicker.setWidth(32, forSegment: i)
        }
        strokePicker.selectedSegment = 1
        strokePicker.target = self
        strokePicker.action = #selector(strokeWidthChanged)
        strokePicker.setAccessibilityLabel("Stroke width")
        strokeGroup.addArrangedSubview(separator())
        strokeGroup.addArrangedSubview(strokePicker)
        stack.addArrangedSubview(strokeGroup)

        // Contextual Eraser Mode & Size Controls
        eraserGroup.orientation = .horizontal
        eraserGroup.spacing = 6
        eraserModePicker.controlSize = .small
        eraserModePicker.selectedSegment = 0
        eraserModePicker.target = self
        eraserModePicker.action = #selector(eraserModeChanged)
        eraserModePicker.setToolTip("Erase whole annotation on touch", forSegment: 0)
        eraserModePicker.setToolTip("Split ink strokes at eraser path (⌥ to toggle)", forSegment: 1)
        eraserSizePicker.controlSize = .small
        eraserSizePicker.selectedSegment = 1
        eraserSizePicker.target = self
        eraserSizePicker.action = #selector(eraserSizeChanged)
        eraserSizePicker.setAccessibilityLabel("Eraser size")
        eraserGroup.addArrangedSubview(eraserModePicker)
        eraserGroup.addArrangedSubview(eraserSizePicker)
        stack.addArrangedSubview(eraserGroup)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(spacer)

        let done = NSButton(title: "Done", target: self, action: #selector(doneClicked))
        done.bezelStyle = .rounded
        done.controlSize = .small
        stack.addArrangedSubview(done)
    }

    func sync(
        tool: AnnotationTool, isPanMode: Bool, color: AnnotationColor,
        strokeWidth: CGFloat, eraserMode: EraserMode, eraserSize: EraserSize
    ) {
        guard isViewLoaded else { return }
        for (t, btn) in toolButtons {
            btn.state = (!isPanMode && t == tool) ? .on : .off
        }
        panButton.state = isPanMode ? .on : .off

        if shapeTools.contains(tool) {
            activeShape = tool
            shapeButton.contentTintColor = .controlAccentColor
        } else {
            shapeButton.contentTintColor = nil
        }
        shapeButton.item(at: 0)?.image = NSImage(systemSymbolName: activeShape.symbolName, accessibilityDescription: activeShape.title)
        for item in shapeButton.menu?.items.dropFirst() ?? [] {
            item.state = (AnnotationTool.allCases.indices.contains(item.tag) && AnnotationTool.allCases[item.tag] == tool) ? .on : .off
        }

        for (c, swatch) in colorSwatches {
            swatch.isChosen = (c == color)
        }

        let isEraser = !isPanMode && tool == .eraser
        let showsColors = !isPanMode && tool != .select && tool != .eraser
        let showsStroke = !isPanMode && ([.ink, .rectangle, .ellipse, .line, .arrow].contains(tool))

        colorGroup.isHidden = !showsColors
        strokeGroup.isHidden = !showsStroke
        eraserGroup.isHidden = !isEraser
        eraserModePicker.selectedSegment = eraserMode.rawValue
        eraserSizePicker.selectedSegment = eraserSize.rawValue
        eraserSizePicker.isHidden = eraserMode != .partial

        if let idx = strokeWidths.firstIndex(where: { abs($0 - strokeWidth) < 0.25 }) {
            strokePicker.selectedSegment = idx
        }
    }

    @objc private func toolButtonClicked(_ sender: NSButton) {
        guard AnnotationTool.allCases.indices.contains(sender.tag) else { return }
        onSelectTool?(AnnotationTool.allCases[sender.tag])
    }

    @objc private func panButtonClicked() { onTogglePan?() }

    @objc private func shapeItemPicked(_ sender: NSMenuItem) {
        guard AnnotationTool.allCases.indices.contains(sender.tag) else { return }
        onSelectTool?(AnnotationTool.allCases[sender.tag])
    }

    @objc private func colorSwatchClicked(_ sender: ColorSwatchButton) {
        onSelectColor?(sender.annotationColor)
    }

    @objc private func strokeWidthChanged() {
        let idx = strokePicker.selectedSegment
        guard strokeWidths.indices.contains(idx) else { return }
        onSelectStrokeWidth?(strokeWidths[idx])
    }

    @objc private func eraserModeChanged() {
        guard let mode = EraserMode(rawValue: eraserModePicker.selectedSegment) else { return }
        eraserSizePicker.isHidden = mode != .partial
        onSelectEraserMode?(mode)
    }

    @objc private func eraserSizeChanged() {
        guard let size = EraserSize(rawValue: eraserSizePicker.selectedSegment) else { return }
        onSelectEraserSize?(size)
    }

    @objc private func doneClicked() { onDone?() }
}

/// Crisp 18pt circular color swatch button with an accent selection ring.
private final class ColorSwatchButton: NSButton {
    let annotationColor: AnnotationColor
    var isChosen: Bool = false { didSet { needsDisplay = true } }

    init(color: AnnotationColor) {
        self.annotationColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        title = ""
        toolTip = color.title
        setAccessibilityLabel(color.title)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 20).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let dotRect = bounds.insetBy(dx: 3.5, dy: 3.5)
        let dot = NSBezierPath(ovalIn: dotRect)
        annotationColor.nsColor.setFill()
        dot.fill()
        NSColor.labelColor.withAlphaComponent(0.30).setStroke()
        dot.lineWidth = 0.85
        dot.stroke()

        if isChosen {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.25, dy: 1.25))
            NSColor.controlAccentColor.setStroke()
            ring.lineWidth = 1.8
            ring.stroke()
        }
    }
}
