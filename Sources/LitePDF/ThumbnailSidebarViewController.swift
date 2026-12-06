import AppKit
import DocumentStore
import PDFKit
import ReaderCore
import ThumbnailPipeline

private final class ThumbnailCell: NSTableCellView {
    let preview = NSImageView()
    let number = NSTextField(labelWithString: "")
    var task: Task<Void, Never>?
    var key: ThumbnailKey?

    override init(frame: NSRect) {
        super.init(frame: frame)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.contentTintColor = .tertiaryLabelColor
        number.alignment = .center
        number.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        for item in [preview, number] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            addSubview(item)
        }
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            preview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            preview.bottomAnchor.constraint(equalTo: number.topAnchor, constant: -5),
            number.centerXAnchor.constraint(equalTo: centerXAnchor),
            number.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
    }

    required init?(coder: NSCoder) { nil }
}

final class ThumbnailSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    var onPage: ((Int) -> Void)?
    let table = ThumbnailTableView()
    private static let pageType = NSPasteboard.PasteboardType("dev.litepdf.thumbnail-page-id")
    private var scroll: NSScrollView!
    private weak var session: DocumentSession?
    private(set) var worker: ThumbnailWorker?
    private var installedRevision: DocumentRevision?
    var snapshotRevision: DocumentRevision? { installedRevision }
    private var editedPageIDs: Set<PageID> = []
    private var liveOverrides: [PageID: (rotation: Int, width: Int, height: Int, image: NSImage)] = [:]
    var onWorkerChanged: (() -> Void)?
    var onPagesRefreshed: ((Set<PageID>) -> Void)?
    private var currentRow: Int?
    private var synchronizing = false
    private var prefetchTask: Task<Void, Never>?

    override func loadView() {
        scroll = sidebarScrollView(for: table, title: "Page thumbnails")
        view = scroll
        table.rowHeight = 128
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.sidebar = self
        table.registerForDraggedTypes([Self.pageType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateVisibleRange),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    func setSession(_ newSession: DocumentSession) {
        replaceWorker(with: nil)
        installedRevision = nil
        editedPageIDs.removeAll()
        liveOverrides.removeAll()
        table.toolTip = nil
        if session !== newSession { currentRow = nil }
        session = newSession
        if isViewLoaded { table.reloadData() }
        onWorkerChanged?()
    }

    func install(_ data: Data, revision: DocumentRevision, password: String? = nil) {
        table.toolTip = nil
        editedPageIDs.removeAll()
        liveOverrides.removeAll()
        installedRevision = revision
        replaceWorker(with: ThumbnailWorker(data: data, revision: revision, password: password))
        if isViewLoaded {
            table.reloadData()
            if let currentRow { select(row: currentRow, scroll: false) }
            updateVisibleRange()
        }
        onWorkerChanged?()
    }

    /// Surgically re-render only the edited page(s) in-place without destroying the worker or LRU cache.
    func refreshEditedPages(_ pageIDs: Set<PageID>, revision: DocumentRevision) {
        guard let session else { return }
        installedRevision = revision
        editedPageIDs.formUnion(pageIDs)
        for id in pageIDs { liveOverrides.removeValue(forKey: id) }
        if let worker {
            Task { await worker.invalidate(pageIDs: pageIDs) }
        }
        if isViewLoaded {
            let rows = IndexSet(pageIDs.compactMap { session.identities.index(of: $0) })
            if !rows.isEmpty {
                table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
            }
        }
        onPagesRefreshed?(pageIDs)
    }

    func liveThumbnail(for id: PageID, pixelWidth: Int, pixelHeight: Int, backingScale: CGFloat) -> NSImage? {
        guard editedPageIDs.contains(id), let session, let page = session.identities.page(for: id) else { return nil }
        let rotation = ((page.rotation % 360) + 360) % 360
        if let cached = liveOverrides[id],
           cached.rotation == rotation, cached.width == pixelWidth, cached.height == pixelHeight {
            return cached.image
        }
        guard let cgImage = ThumbnailWorker.renderLivePage(page, pixelWidth: pixelWidth, pixelHeight: pixelHeight) else {
            return nil
        }
        let size = NSSize(width: CGFloat(cgImage.width) / backingScale, height: CGFloat(cgImage.height) / backingScale)
        let image = NSImage(cgImage: cgImage, size: size)
        liveOverrides[id] = (rotation: rotation, width: pixelWidth, height: pixelHeight, image: image)
        return image
    }

    func trimMemory(aggressive: Bool = false) {
        if aggressive { liveOverrides.removeAll() }
        if let worker {
            Task {
                await worker.trimCache(toBytes: aggressive ? 0 : 4 * 1024 * 1024)
                await worker.releaseIdleDecoders()
            }
        }
    }

    func snapshotFailed(_ error: any Error) {
        table.toolTip = "Could not refresh thumbnails. \(error.localizedDescription)"
    }

    private func replaceWorker(with replacement: ThumbnailWorker?) {
        prefetchTask?.cancel()
        if let old = worker { Task { await old.cancelAll() } }
        worker = replacement
    }

    func select(row: Int, scroll: Bool = true) {
        currentRow = row
        guard isViewLoaded, table.selectedRow != row, row >= 0, row < table.numberOfRows else { return }
        synchronizing = true
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        if scroll { table.scrollRowToVisible(row) }
        synchronizing = false
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateVisibleRange()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateVisibleRange()
    }

    func stopRendering() {
        prefetchTask?.cancel()
        if let worker {
            prefetchTask = Task {
                guard !Task.isCancelled else { return }
                await worker.cancelAll()
                await worker.releaseIdleDecoders()
            }
        }
    }

    func resumeRendering() {
        guard isViewLoaded else { return }
        table.reloadData()
        if let currentRow { select(row: currentRow, scroll: false) }
        updateVisibleRange()
    }

    private func request(at index: Int) -> ThumbnailRequest? {
        guard let worker, let session, let id = session.identities.id(at: index),
              let page = session.document.page(at: index) else { return nil }
        let size = InteractivePDFView.displaySize(of: page)
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let scale = min(144 / size.width, 98 / size.height) * (view.window?.backingScaleFactor ?? 1)
        let key = ThumbnailKey(revision: worker.revision, pageID: id, rotation: page.rotation,
                               pixelWidth: max(1, Int((size.width * scale).rounded())),
                               pixelHeight: max(1, Int((size.height * scale).rounded())))
        return ThumbnailRequest(key: key, pageIndex: index)
    }

    @objc func updateVisibleRange() {
        guard isViewLoaded, view.window != nil, !view.isHiddenOrHasHiddenAncestor, let worker else { return }
        let rows = table.rows(in: table.visibleRect)
        guard rows.length > 0, rows.location != NSNotFound else { return }
        let end = min(NSMaxRange(rows), table.numberOfRows)
        guard rows.location < end else { return }
        let visible = rows.location..<end
        let padded = max(0, rows.location - 2)..<min(table.numberOfRows, end + 2)
        let indices = Array(visible) + padded.filter { !visible.contains($0) }
        let requests = indices.compactMap { row -> ThumbnailRequest? in
            if let id = session?.identities.id(at: row), editedPageIDs.contains(id) { return nil }
            return request(at: row)
        }
        prefetchTask?.cancel()
        prefetchTask = Task {
            guard !Task.isCancelled else { return }
            await worker.prefetch(requests)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { session?.document.pageCount ?? 0 }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let id = session?.identities.id(at: row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(id.rawValue.uuidString, forType: Self.pageType)
        return item
    }

    private func draggedPage(from source: Any?, item: NSPasteboardItem?) -> PageID? {
        guard source as? NSTableView === table, let value = item?.string(forType: Self.pageType),
              let uuid = UUID(uuidString: value) else { return nil }
        return PageID(rawValue: uuid)
    }

    private func destinationIndex(for id: PageID, beforeRow row: Int) -> Int? {
        guard let session, let original = session.identities.index(of: id),
              (0...session.document.pageCount).contains(row) else { return nil }
        let index = row > original ? row - 1 : row
        return index == original ? nil : index
    }

    var selectedPageIDs: [PageID] {
        guard let session else { return [] }
        return table.selectedRowIndexes.compactMap { session.identities.id(at: $0) }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        let items = info.draggingPasteboard.pasteboardItems ?? []
        let ids = items.compactMap { draggedPage(from: info.draggingSource, item: $0) }
        guard !ids.isEmpty else { return [] }
        if ids.count == 1 {
            guard destinationIndex(for: ids[0], beforeRow: row) != nil else { return [] }
        } else {
            guard let session, (0...session.document.pageCount).contains(row) else { return [] }
        }
        tableView.setDropRow(row, dropOperation: .above)
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard dropOperation == .above else { return false }
        let items = info.draggingPasteboard.pasteboardItems ?? []
        if items.count > 1 {
            return movePages(from: info.draggingSource, items: items, beforeRow: row)
        }
        return movePage(from: info.draggingSource, item: items.first, beforeRow: row)
    }

    @discardableResult
    func movePages(from source: Any?, items: [NSPasteboardItem], beforeRow row: Int) -> Bool {
        let reader = table.window?.windowController as? ReaderWindowController
        guard let session, reader?.commitPendingEdits() != false else { return false }
        let draggedSet = Set(items.compactMap { draggedPage(from: source, item: $0) })
        let before = session.identities.pageIDs
        let orderedDragged = before.filter { draggedSet.contains($0) }
        guard !orderedDragged.isEmpty, (0...before.count).contains(row) else { return false }
        let remaining = before.filter { !draggedSet.contains($0) }
        let adjusted = before.prefix(row).filter { !draggedSet.contains($0) }.count
        var after = remaining
        after.insert(contentsOf: orderedDragged, at: adjusted)
        guard after != before else { return false }
        do {
            try session.apply(.reorderPages(before: before, after: after))
            synchronizing = true
            table.selectRowIndexes(IndexSet(adjusted..<(adjusted + orderedDragged.count)), byExtendingSelection: false)
            synchronizing = false
            onPage?(adjusted)
            return true
        } catch {
            reader?.presentPageError(error)
            return false
        }
    }

    @discardableResult
    func movePage(from source: Any?, item: NSPasteboardItem?, beforeRow row: Int) -> Bool {
        let reader = table.window?.windowController as? ReaderWindowController
        guard let session, let id = draggedPage(from: source, item: item), let from = session.identities.index(of: id),
              let to = destinationIndex(for: id, beforeRow: row),
              reader?.commitPendingEdits() != false else { return false }
        let before = session.identities.pageIDs
        var after = before
        after.insert(after.remove(at: from), at: to)
        do {
            try session.apply(.reorderPages(before: before, after: after))
            select(row: to)
            onPage?(to)
            return true
        } catch {
            reader?.presentPageError(error)
            return false
        }
    }

    fileprivate func contextMenu(at row: Int) -> NSMenu? {
        guard let session, let id = session.identities.id(at: row) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let multi = table.selectedRowIndexes.count > 1 && table.selectedRowIndexes.contains(row)
        if multi {
            let ids = selectedPageIDs
            let n = ids.count
            let actions: [(String, Selector, Any)] = [
                ("Rotate \(n) Pages Right (90°)", #selector(ReaderWindowController.rotatePageRight(_:)), ids),
                ("Rotate \(n) Pages Left (90°)", #selector(ReaderWindowController.rotatePageLeft(_:)), ids),
                ("Duplicate \(n) Pages", #selector(ReaderWindowController.duplicatePage(_:)), ids),
                ("Extract \(n) Pages…", #selector(ReaderWindowController.extractPages(_:)), ids),
                ("Delete \(n) Pages", #selector(ReaderWindowController.deleteCurrentPage(_:)), ids)
            ]
            for (title, action, payload) in actions {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = table.window?.windowController
                item.representedObject = payload
                item.isEnabled = action != #selector(ReaderWindowController.deleteCurrentPage(_:))
                    || ids.count < session.document.pageCount
            }
            return menu
        }
        let actions = [
            ("Rotate Right (90°)", #selector(ReaderWindowController.rotatePageRight(_:))),
            ("Rotate Left (90°)", #selector(ReaderWindowController.rotatePageLeft(_:))),
            ("Insert PDF After Page…", #selector(ReaderWindowController.insertPDF(_:))),
            ("Extract Page…", #selector(ReaderWindowController.extractPages(_:))),
            ("Delete Page", #selector(ReaderWindowController.deleteCurrentPage(_:)))
        ]
        for (title, action) in actions {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = table.window?.windowController
            item.representedObject = id
            item.isEnabled = action != #selector(ReaderWindowController.deleteCurrentPage(_:)) || session.document.pageCount > 1
        }
        return menu
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("thumbnail")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? ThumbnailCell ?? ThumbnailCell(frame: .zero)
        cell.identifier = id
        cell.task?.cancel()
        cell.key = nil
        cell.preview.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
        cell.number.stringValue = String(row + 1)
        cell.setAccessibilityLabel("Page \(row + 1)")
        guard let worker, let item = request(at: row) else { return cell }
        cell.key = item.key
        let scale = view.window?.backingScaleFactor ?? 1
        if let live = liveThumbnail(for: item.key.pageID, pixelWidth: item.key.pixelWidth,
                                    pixelHeight: item.key.pixelHeight, backingScale: scale) {
            cell.preview.image = live
            return cell
        }
        cell.task = Task { [weak cell] in
            guard let image = try? await worker.image(for: item), !Task.isCancelled, cell?.key == item.key else { return }
            let size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
            cell?.preview.image = NSImage(cgImage: image, size: size)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? ThumbnailCell)?.task?.cancel()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !synchronizing, table.selectedRowIndexes.count == 1, table.selectedRow >= 0 else { return }
        currentRow = table.selectedRow
        onPage?(table.selectedRow)
    }
}

final class ThumbnailTableView: NSTableView {
    weak var sidebar: ThumbnailSidebarViewController?

    override func menu(for event: NSEvent) -> NSMenu? {
        sidebar?.contextMenu(at: row(at: convert(event.locationInWindow, from: nil)))
    }
}
