import AppKit
import PDFKitEngine
import ReaderCore

final class SearchSidebarViewController: NSViewController, NSSearchFieldDelegate, NSTableViewDelegate, NSTableViewDataSource {
    var onHit: ((SearchHit) -> Void)?
    var onHitWithContext: ((SearchHit, [SearchHit]) -> Void)?
    var onClear: (() -> Void)?
    private let field = NSSearchField()
    private let count = NSTextField(labelWithString: "")
    private let navigation = NSSegmentedControl()
    private let table = NSTableView()
    private var data: Data?
    private var password: String?
    private var pageIDs = [PageID]()
    private var hits = [SearchHit]()
    private var searchTask: Task<Void, Never>?

    override func loadView() {
        view = NSView()
        field.placeholderString = "Search document"
        field.setAccessibilityLabel("Search document")
        field.delegate = self
        field.sendsSearchStringImmediately = true
        navigation.segmentCount = 2
        navigation.trackingMode = .momentary
        for (index, symbol) in ["chevron.up", "chevron.down"].enumerated() {
            let title = index == 0 ? "Previous match" : "Next match"
            navigation.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: title), forSegment: index)
            navigation.setToolTip(title, forSegment: index)
        }
        navigation.controlSize = .small
        navigation.target = self
        navigation.action = #selector(step)
        navigation.isEnabled = !hits.isEmpty
        count.font = .systemFont(ofSize: 11)
        count.textColor = .secondaryLabelColor
        let scroll = sidebarScrollView(for: table, title: "Search results")
        table.rowHeight = 58
        table.dataSource = self
        table.delegate = self
        for item in [field, count, navigation, scroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: view.topAnchor, constant: 2),
            field.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 9),
            field.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -9),
            navigation.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 6),
            navigation.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            count.centerYAnchor.constraint(equalTo: navigation.centerYAnchor),
            count.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 2),
            count.trailingAnchor.constraint(lessThanOrEqualTo: navigation.leadingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: navigation.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    func focusField() {
        view.window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    func prepareForRevision() {
        data = nil
        password = nil
        pageIDs = []
        clearResults()
    }

    func install(_ snapshot: Data, pageIDs: [PageID], password: String? = nil) {
        data = snapshot
        self.password = password
        self.pageIDs = pageIDs
        if isViewLoaded { search() }
    }

    func snapshotFailed(_ error: any Error) {
        if isViewLoaded { count.stringValue = error.localizedDescription }
    }

    func controlTextDidChange(_ obj: Notification) { search() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)), !hits.isEmpty else { return false }
        navigate(by: 1)
        return true
    }

    func cancelSearch() { searchTask?.cancel() }

    private func clearResults() {
        cancelSearch()
        hits = []
        table.reloadData()
        navigation.isEnabled = false
        count.stringValue = ""
        onClear?()
    }

    private func search() {
        clearResults()
        let query = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        count.stringValue = "Searching…"
        guard let data else { return }
        let ids = pageIDs
        let pwd = password
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                let results = try await PDFSelectionHelper.search(query, data: data, pageIDs: ids, password: pwd)
                try Task.checkCancellation()
                guard let self else { return }
                hits = results
                table.reloadData()
                navigation.isEnabled = !results.isEmpty
                count.stringValue = results.isEmpty ? "No matches" : "\(results.count) \(results.count == 1 ? "match" : "matches")"
                if !results.isEmpty, view.window != nil, !view.isHiddenOrHasHiddenAncestor { navigate(by: 1) }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.count.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func step() { navigate(by: navigation.selectedSegment == 0 ? -1 : 1) }

    private func notifyHit(_ hit: SearchHit) {
        if let onHitWithContext {
            let samePage = hits.filter { $0.pageID == hit.pageID }
            onHitWithContext(hit, samePage)
        } else {
            onHit?(hit)
        }
    }

    func navigate(by offset: Int) {
        guard !hits.isEmpty else { return }
        let current = table.selectedRow
        let next = current < 0 ? (offset > 0 ? 0 : hits.count - 1) : (current + offset + hits.count) % hits.count
        if next == current { notifyHit(hits[next]) }
        else { table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false) }
        table.scrollRowToVisible(next)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let hit = hits[row]
        let cell = SidebarTextCell.row(in: tableView, title: "Page \(hit.pageIndex + 1)", detail: hit.snippet)
        let query = hit.matchText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !query.isEmpty {
            let attributed = NSMutableAttributedString(
                string: hit.snippet,
                attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]
            )
            let range = (hit.snippet as NSString).range(of: query, options: [.caseInsensitive])
            if range.location != NSNotFound {
                attributed.addAttributes([
                    .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: NSColor.labelColor
                ], range: range)
            }
            cell.detail.attributedStringValue = attributed
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if hits.indices.contains(table.selectedRow) { notifyHit(hits[table.selectedRow]) }
    }
}
