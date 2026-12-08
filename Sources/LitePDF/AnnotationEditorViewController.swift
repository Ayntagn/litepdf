import AppKit
import DocumentStore
import PDFKitEngine
import ReaderCore

/// The inspector and the canvas popover edit the same session records.
final class AnnotationEditorViewController: NSViewController, NSTextViewDelegate {
    let session: DocumentSession
    private(set) var record: AnnotationRecord
    var didCommit: (() -> Void)?
    var onDelete: (() -> Void)?

    private let textScroll = NSTextView.scrollableTextView()
    // NSTextView.scrollableTextView() supplies a vertically resizable NSTextView as its document.
    var contents: NSTextView { textScroll.documentView as! NSTextView }
    private let textUndo = UndoManager()
    private let sizeRow = NSStackView()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let sizeField = NSTextField()
    private let stepper = NSStepper()
    private let applyButton = NSButton(title: "Apply", target: nil, action: nil)
    private var swatches: [NSButton] = []

    private var isMarkup: Bool {
        [.highlight, .underline, .strikeOut].contains(record.kind)
    }

    init(session: DocumentSession, record: AnnotationRecord) {
        self.session = session
        self.record = record
        super.init(nibName: nil, bundle: nil)
        let extra: CGFloat = isMarkup ? 34 : 0
        preferredContentSize = NSSize(width: 268, height: (hasSizeControl ? 182 : 158) + extra)
    }

    required init?(coder: NSCoder) { nil }

    private var hasSizeControl: Bool {
        switch record.kind {
        case .freeText, .rectangle, .ellipse, .line, .arrow, .ink: true
        case .highlight, .underline, .strikeOut, .stickyNote: false
        }
    }

    private var current: AnnotationRecord? {
        session.annotationsByPage[record.pageID]?.first { $0.id == record.id }
    }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 10, bottom: 9, right: 10)
        view = stack

        if isMarkup, let page = session.identities.page(for: record.pageID) {
            let excerpt = MarkupExcerpt.text(for: record, on: page)
            if !excerpt.isEmpty {
                let quote = NSTextField(wrappingLabelWithString: "“\(excerpt.replacingOccurrences(of: "\n", with: " "))”")
                quote.font = .systemFont(ofSize: 11)
                quote.textColor = .secondaryLabelColor
                quote.maximumNumberOfLines = 2
                quote.lineBreakMode = .byTruncatingTail
                quote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                stack.addArrangedSubview(quote)
                quote.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
            }
        }

        let label = NSTextField(labelWithString: isMarkup ? "Note (optional)" : "Contents")
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        stack.addArrangedSubview(label)

        contents.isRichText = false
        contents.importsGraphics = false
        contents.font = .systemFont(ofSize: 12)
        contents.textContainerInset = NSSize(width: 3, height: 3)
        contents.isAutomaticQuoteSubstitutionEnabled = false
        contents.isAutomaticDashSubstitutionEnabled = false
        contents.allowsUndo = true
        contents.delegate = self
        contents.setAccessibilityLabel("Annotation contents")
        contents.string = record.contents
        textScroll.borderType = .bezelBorder
        textScroll.autohidesScrollers = true
        textScroll.hasHorizontalScroller = false
        stack.addArrangedSubview(textScroll)
        textScroll.heightAnchor.constraint(equalToConstant: 54).isActive = true

        let colors = NSStackView()
        colors.spacing = 3
        for (index, choice) in AnnotationColor.allCases.enumerated() {
            let button = NSButton()
            button.tag = index
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.contentTintColor = choice.nsColor
            button.toolTip = choice.title
            button.setAccessibilityLabel(choice.title)
            button.target = self
            button.action = #selector(pickColor(_:))
            button.widthAnchor.constraint(equalToConstant: 18).isActive = true
            button.heightAnchor.constraint(equalToConstant: 18).isActive = true
            colors.addArrangedSubview(button)
            swatches.append(button)
        }
        stack.addArrangedSubview(colors)

        sizeLabel.font = .systemFont(ofSize: 11)
        sizeField.controlSize = .small
        sizeField.alignment = .right
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 3
        sizeField.formatter = formatter
        sizeField.cell?.sendsActionOnEndEditing = true
        sizeField.target = self
        sizeField.action = #selector(editSize(_:))
        sizeField.widthAnchor.constraint(equalToConstant: 44).isActive = true
        stepper.controlSize = .small
        stepper.target = self
        stepper.action = #selector(editSize(_:))
        stepper.valueWraps = false
        sizeRow.spacing = 4
        for item in [sizeLabel, NSView(), sizeField, stepper] {
            sizeRow.addArrangedSubview(item)
        }
        stack.addArrangedSubview(sizeRow)

        let delete = NSButton(title: "Delete", target: self, action: #selector(deleteAnnotation))
        delete.controlSize = .small
        delete.setAccessibilityLabel("Delete annotation")
        applyButton.controlSize = .small
        applyButton.target = self
        applyButton.action = #selector(commitContents)
        let actions = NSStackView(views: [delete, NSView(), applyButton])
        stack.addArrangedSubview(actions)
        for item in [textScroll, sizeRow, actions] as [NSView] {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        }
        updateControls()
    }

    func refresh(_ updated: AnnotationRecord) {
        guard updated.id == record.id, updated.pageID == record.pageID else { return }
        let contentsChanged = updated.contents != record.contents
        record = updated
        guard isViewLoaded else { return }
        // Keep a typing draft through geometry/style changes. An external contents edit or undo
        // replaces its baseline so closing either editor cannot silently restore stale text.
        if contentsChanged && contents.string != record.contents {
            contents.string = record.contents
            textUndo.removeAllActions()
        }
        updateControls()
    }

    private func updateControls() {
        for (button, choice) in zip(swatches, AnnotationColor.allCases) {
            let selected = choice.color(for: record.kind).isClose(to: record.color)
            let symbol = selected ? "checkmark.circle.fill" : "circle.fill"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: choice.title)
            button.setAccessibilityValue(selected ? "Selected" : "")
        }
        sizeRow.isHidden = !hasSizeControl
        if hasSizeControl {
            let font = record.kind == .freeText
            let size = font ? record.fontSize ?? 12 : record.lineWidth
            sizeLabel.stringValue = font ? "Font size (pt)" : "Line width (pt)"
            sizeField.setAccessibilityLabel(sizeLabel.stringValue)
            sizeField.toolTip = font ? "Font size in points" : "Line width in points"
            stepper.setAccessibilityLabel(sizeLabel.stringValue)
            stepper.minValue = font ? 1 : 0.25
            stepper.maxValue = Double.greatestFiniteMagnitude
            stepper.increment = font ? 1 : 0.25
            stepper.doubleValue = size
            if sizeField.currentEditor() == nil { sizeField.doubleValue = size }
        }
        applyButton.isEnabled = contents.string != record.contents
    }

    func focusContents() {
        _ = view.window?.makeFirstResponder(contents)
        contents.setSelectedRange(NSRange(location: (contents.string as NSString).length, length: 0))
    }

    func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    func textDidChange(_ notification: Notification) {
        applyButton.isEnabled = contents.string != record.contents
    }

    func textDidEndEditing(_ notification: Notification) { commitContents() }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        commitContents()
    }

    @objc func commitContents() {
        if isViewLoaded, sizeField.currentEditor() != nil {
            sizeField.validateEditing()
            editSize(sizeField)
        }
        guard isViewLoaded, contents.string != record.contents, let current else { return }
        guard current.contents == record.contents else {
            refresh(current)
            return
        }
        let text = contents.string
        edit { $0.contents = text }
        textUndo.removeAllActions()
    }

    @objc private func pickColor(_ button: NSButton) {
        let choices = AnnotationColor.allCases
        guard choices.indices.contains(button.tag) else { return }
        chooseColor(choices[button.tag])
    }

    func chooseColor(_ choice: AnnotationColor) {
        edit { $0.color = choice.color(for: $0.kind) }
    }

    @objc private func editSize(_ sender: NSControl) {
        setSize(sender.doubleValue)
        sizeField.doubleValue = record.kind == .freeText ? record.fontSize ?? 12 : record.lineWidth
        if let editor = sizeField.currentEditor() as? NSTextView {
            editor.string = sizeField.stringValue
        }
    }

    func setSize(_ size: CGFloat) {
        guard hasSizeControl, size.isFinite, size > 0 else {
            if isViewLoaded { sizeField.doubleValue = record.kind == .freeText ? record.fontSize ?? 12 : record.lineWidth }
            return
        }
        edit {
            if $0.kind == .freeText { $0.fontSize = size }
            else { AnnotationGeometry.setLineWidth(size, in: &$0) }
        }
    }

    private func edit(_ change: (inout AnnotationRecord) -> Void) {
        guard let before = current else { return }
        var after = before
        change(&after)
        guard after != before else { refresh(before); return }
        after.modificationDate = Date()
        do {
            try session.apply(.updateAnnotation(before: before, after: after))
            refresh(after)
            didCommit?()
        } catch {
            if let window = view.window { _ = window.presentError(error) }
        }
    }

    @objc func deleteAnnotation() {
        commitContents()
        guard let current else { return }
        do {
            try session.apply(.removeAnnotation(current))
            onDelete?()
        } catch {
            if let window = view.window { _ = window.presentError(error) }
        }
    }
}
