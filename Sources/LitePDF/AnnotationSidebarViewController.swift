import AppKit
import DocumentStore
import PDFKitEngine
import ReaderCore

enum AnnotationFilter: Int, CaseIterable {
    case all, markups, notes, shapesAndInk

    var title: String {
        switch self {
        case .all: "All"
        case .markups: "Markups"
        case .notes: "Notes"
        case .shapesAndInk: "Shapes & Ink"
        }
    }

    func includes(_ kind: AnnotationKind) -> Bool {
        switch kind {
        case .highlight, .underline, .strikeOut: self == .all || self == .markups
        case .stickyNote, .freeText: self == .all || self == .notes
        case .rectangle, .ellipse, .line, .arrow, .ink: self == .all || self == .shapesAndInk
        }
    }
}

final class AnnotationSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private struct Row {
        let pageIndex: Int
        let record: AnnotationRecord
    }

    private var session: DocumentSession?
    private let excerptCache = NSCache<NSString, NSString>()
    private var allRows: [Row] = []
    private var matches: [Row] = []
    private var updatingTable = false
    private let filterPicker = NSPopUpButton(frame: .zero)
    private let count = NSTextField(labelWithString: "")
    private let results = AnnotationTable()
    private let separator = NSBox()
    private let editorSlot = NSView()
    private(set) var editor: AnnotationEditorViewController?
    private(set) var filter = AnnotationFilter.all
    private var selected: AnnotationRecord.Reference?
    var selectedAnnotationID: String? { selected?.id }
    var onSelection: ((String?) -> Void)?

    var tableView: NSTableView { results }

    func connect(to canvas: InteractivePDFView) {
        onSelection = { [weak self, weak canvas] id in
            canvas?.selectAnnotation(id, on: self?.selected?.pageID, reveal: true)
        }
        canvas.onAnnotationSelection = { [weak self, weak canvas] id in
            self?.selectAnnotation(id, on: canvas?.selectedAnnotation?.pageID)
        }
    }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        view = stack

        filterPicker.addItems(withTitles: AnnotationFilter.allCases.map(\.title))
        filterPicker.controlSize = .small
        filterPicker.setAccessibilityLabel("Filter annotations")
        filterPicker.target = self
        filterPicker.action = #selector(changeFilter(_:))
        count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.lineBreakMode = .byTruncatingTail
        let bar = NSStackView(views: [filterPicker, NSView(), count])
        bar.edgeInsets = NSEdgeInsets(top: 2, left: 9, bottom: 4, right: 9)
        bar.spacing = 4
        let scroll = sidebarScrollView(for: results, title: "Annotations")
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        results.rowHeight = 56
        results.dataSource = self
        results.delegate = self
        results.repeatClick = { [weak self] in
            guard let self, let selectedAnnotationID else { return }
            onSelection?(selectedAnnotationID)
        }
        separator.boxType = .separator
        for item in [bar, scroll, separator, editorSlot] as [NSView] {
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        reloadTable()
    }

    func display(_ session: DocumentSession) {
        let replacingSession = self.session !== session
        if replacingSession {
            commitAnnotationEdits()
            self.session = session
            excerptCache.removeAllObjects()
            filter = .all
            selected = nil
        }
        readRows(from: session)
        let lostSelection = selected.map { reference in !allRows.contains { $0.record.reference == reference } } ?? false
        if lostSelection { selected = nil }
        reloadTable()
        if lostSelection { onSelection?(nil) }
    }

    private func readRows(from session: DocumentSession) {
        allRows = session.annotationsByPage.compactMap { id, records in
            session.identities.index(of: id).map { (index: $0, records: records) }
        }.sorted { $0.index < $1.index }.flatMap { page in
            page.records.map { Row(pageIndex: page.index, record: $0) }
        }
    }

    func commitAnnotationEdits() { editor?.commitContents() }

    @objc private func changeFilter(_ sender: NSPopUpButton) {
        if let filter = AnnotationFilter(rawValue: sender.indexOfSelectedItem) { setFilter(filter) }
    }

    func setFilter(_ filter: AnnotationFilter) {
        guard filter != self.filter else { return }
        self.filter = filter
        let row = allRows.first { $0.record.reference == selected }
        let clear = row.map { !filter.includes($0.record.kind) } ?? false
        if clear {
            commitAnnotationEdits()
            selected = nil
        }
        reloadTable()
        if clear { onSelection?(nil) }
    }

    /// An inbound canvas selection updates the table without asking the canvas to navigate again.
    func selectAnnotation(_ id: String?, on pageID: PageID? = nil) {
        func matchesTarget(_ row: Row) -> Bool {
            row.record.id == id && (pageID == nil || row.record.pageID == pageID)
        }
        var row = allRows.first(where: matchesTarget)
        var needsReload = false
        if id != nil, row == nil, let session {
            // A gesture can create and select an annotation before the window observes its revision.
            readRows(from: session)
            row = allRows.first(where: matchesTarget)
            needsReload = true
        }
        if selected != row?.record.reference { commitAnnotationEdits() }
        selected = row?.record.reference
        if let row, !filter.includes(row.record.kind) {
            filter = .all
            needsReload = true
        }
        if needsReload { reloadTable(scrollToSelection: true) }
        else if isViewLoaded { syncSelection(scroll: true) }
    }

    private func reloadTable(scrollToSelection: Bool = false) {
        matches = allRows.filter { filter.includes($0.record.kind) }
        guard isViewLoaded else { return }
        filterPicker.selectItem(at: filter.rawValue)
        count.stringValue = filter == .all
            ? "\(matches.count) \(matches.count == 1 ? "annotation" : "annotations")"
            : "\(matches.count) of \(allRows.count)"
        syncSelection(scroll: scrollToSelection, reload: true)
    }

    private func syncSelection(scroll: Bool, reload: Bool = false) {
        updatingTable = true
        defer { updatingTable = false }
        if reload { results.reloadData() }
        if let index = matches.firstIndex(where: { $0.record.reference == selected }) {
            if index != results.selectedRow {
                results.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            }
            if scroll { results.scrollRowToVisible(index) }
        } else if results.selectedRow >= 0 {
            results.deselectAll(nil)
        }
        showEditor()
    }

    private func showEditor() {
        let selected = self.selected.flatMap { reference in
            session?.annotationsByPage[reference.pageID]?.first { $0.id == reference.id }
        }
        if let selected, let editor, editor.session === session, editor.record.reference == selected.reference {
            editor.refresh(selected)
            return
        }
        editor?.view.removeFromSuperview()
        editor?.removeFromParent()
        editor = nil
        editorSlot.isHidden = selected == nil
        separator.isHidden = selected == nil
        guard let session, let selected else { return }
        let next = AnnotationEditorViewController(session: session, record: selected)
        next.onDelete = { [weak self] in
            guard let self, let session = self.session else { return }
            self.display(session)
        }
        editor = next
        addChild(next)
        editorSlot.fill(with: next.view)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard matches.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("annotationRow")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? AnnotationRow ?? AnnotationRow(frame: .zero)
        cell.identifier = id
        let item = matches[row]
        cell.display(item.record, page: item.pageIndex + 1, excerpt: excerpt(for: item.record))
        return cell
    }

    private func excerpt(for record: AnnotationRecord) -> String? {
        guard [.highlight, .underline, .strikeOut].contains(record.kind), let session else { return nil }
        let rev = session.pageRevisions[record.pageID] ?? 0
        let key = "\(record.pageID.rawValue.uuidString):\(record.id):\(rev)" as NSString
        if let cached = excerptCache.object(forKey: key) {
            return cached.length > 0 ? cached as String : nil
        }
        guard let page = session.identities.page(for: record.pageID) else { return nil }
        let text = MarkupExcerpt.text(for: record, on: page)
        excerptCache.setObject(text as NSString, forKey: key)
        return text.isEmpty ? nil : text
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updatingTable else { return }
        let index = results.selectedRow
        let reference = matches.indices.contains(index) ? matches[index].record.reference : nil
        guard selected != reference else { return }
        commitAnnotationEdits()
        selected = reference
        showEditor()
        onSelection?(reference?.id)
    }
}

private final class AnnotationTable: NSTableView {
    var repeatClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        let repeatSelection = clicked >= 0 && clicked == selectedRow
        super.mouseDown(with: event)
        if repeatSelection && selectedRow == clicked { repeatClick?() }
    }
}

private final class AnnotationRow: NSTableCellView {
    private let dot = NSImageView()
    private let kind = NSTextField(labelWithString: "")
    private let page = NSTextField(labelWithString: "")
    private let preview = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        dot.imageScaling = .scaleProportionallyUpOrDown
        kind.font = .systemFont(ofSize: 11, weight: .semibold)
        kind.lineBreakMode = .byTruncatingTail
        page.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        page.textColor = .secondaryLabelColor
        page.setContentCompressionResistancePriority(.required, for: .horizontal)
        preview.font = .systemFont(ofSize: 12)
        preview.maximumNumberOfLines = 2
        preview.lineBreakMode = .byTruncatingTail
        for field in [dot, kind, page, preview] as [NSView] {
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
        }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            dot.widthAnchor.constraint(equalToConstant: 10), dot.heightAnchor.constraint(equalTo: dot.widthAnchor),
            dot.centerYAnchor.constraint(equalTo: kind.centerYAnchor),
            kind.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            kind.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            kind.trailingAnchor.constraint(lessThanOrEqualTo: page.leadingAnchor, constant: -5),
            page.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            page.firstBaselineAnchor.constraint(equalTo: kind.firstBaselineAnchor),
            preview.leadingAnchor.constraint(equalTo: kind.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            preview.topAnchor.constraint(equalTo: kind.bottomAnchor, constant: 2),
            preview.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func display(_ record: AnnotationRecord, page pageNumber: Int, excerpt: String? = nil) {
        dot.contentTintColor = record.color.nsColor
        kind.stringValue = AnnotationTool(kind: record.kind).title
        page.stringValue = "p. \(pageNumber)"
        let note = record.contents.trimmingCharacters(in: .whitespacesAndNewlines)
        if let excerpt, !excerpt.isEmpty {
            let quoted = "“\(excerpt.replacingOccurrences(of: "\n", with: " "))”"
            if note.isEmpty {
                preview.textColor = .secondaryLabelColor
                preview.stringValue = quoted
                toolTip = "\(kind.stringValue), page \(pageNumber)\n\(quoted)"
            } else {
                preview.textColor = .labelColor
                preview.stringValue = "\(note)\n\(quoted)"
                toolTip = "\(kind.stringValue), page \(pageNumber)\n\(note)\n\(quoted)"
            }
        } else {
            preview.textColor = .labelColor
            preview.stringValue = record.contents
            toolTip = "\(kind.stringValue), page \(pageNumber)\n\(record.contents)"
        }
    }
}
