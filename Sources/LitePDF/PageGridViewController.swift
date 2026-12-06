import AppKit
import DocumentStore
import PDFKit
import ReaderCore
import ThumbnailPipeline

private final class PageGridCellItem: NSCollectionViewItem {
    static let reuseID = NSUserInterfaceItemIdentifier("PageGridCellItem")

    private let card = NSView()
    private let preview = NSImageView()
    private let label = NSTextField(labelWithString: "")
    var task: Task<Void, Never>?
    var key: ThumbnailKey?
    var pageIndex: Int = 0
    var onDoubleClick: ((Int) -> Void)?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 170, height: 220))
        root.wantsLayer = true
        view = root

        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        card.layer?.cornerRadius = 6
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.12
        card.layer?.shadowRadius = 4
        card.layer?.shadowOffset = CGSize(width: 0, height: -1)

        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.contentTintColor = .tertiaryLabelColor
        label.alignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor

        for sub in [card, label] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(sub)
        }
        preview.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(preview)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            card.bottomAnchor.constraint(equalTo: label.topAnchor, constant: -6),
            preview.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            preview.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 4),
            preview.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -4),
            preview.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
            label.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            label.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),
            label.heightAnchor.constraint(equalToConstant: 16)
        ])
    }

    override var isSelected: Bool {
        didSet { updateSelectionAppearance() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        task?.cancel()
        task = nil
        key = nil
        preview.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
        updateSelectionAppearance()
    }

    func configure(pageIndex: Int, image: NSImage?) {
        self.pageIndex = pageIndex
        label.stringValue = "Page \(pageIndex + 1)"
        view.setAccessibilityLabel("Page \(pageIndex + 1)")
        preview.image = image ?? NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
        updateSelectionAppearance()
    }

    func setThumbnail(_ image: NSImage) {
        preview.image = image
    }

    private func updateSelectionAppearance() {
        guard isViewLoaded else { return }
        if isSelected {
            card.layer?.borderWidth = 2.5
            card.layer?.borderColor = NSColor.controlAccentColor.cgColor
            label.textColor = .controlAccentColor
        } else {
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor.separatorColor.cgColor
            label.textColor = .secondaryLabelColor
        }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount >= 2 {
            onDoubleClick?(pageIndex)
        }
    }
}

private final class PageGridCollectionView: NSCollectionView {
    var contextMenuProvider: ((NSEvent) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?(event)
    }
}

/// Multi-page contact sheet / overview grid sharing the active ThumbnailWorker cache.
/// Supports multi-selection, drag reordering, and batch page operations.
@MainActor
final class PageGridViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private static let pageIDsType = NSPasteboard.PasteboardType("dev.litepdf.grid-page-ids")

    var onOpenPage: ((Int) -> Void)?
    var onCloseGrid: (() -> Void)?
    var onBatchAction: ((BatchAction, [PageID]) -> Void)?

    enum BatchAction {
        case rotateLeft, rotateRight, duplicate, insertBlankAfter, insertPDFAfter, extract, delete
    }

    private weak var session: DocumentSession?
    private weak var thumbnailProvider: ThumbnailSidebarViewController?
    private let scroll = NSScrollView()
    private let collection = PageGridCollectionView()
    private let layout = NSCollectionViewFlowLayout()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let sizeSlider = NSSlider(value: 168, minValue: 120, maxValue: 260, target: nil, action: nil)
    private var actionButtons: [NSButton] = []
    private var deleteButton: NSButton?
    private var cardWidth: CGFloat = 168
    private var prefetchTask: Task<Void, Never>?

    var selectedPageIDs: [PageID] {
        guard let session else { return [] }
        return collection.selectionIndexPaths
            .map(\.item)
            .sorted()
            .compactMap { session.identities.id(at: $0) }
    }

    override func loadView() {
        let root = NSView()
        view = root

        layout.minimumInteritemSpacing = 14
        layout.minimumLineSpacing = 16
        layout.sectionInset = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        updateItemSize()

        collection.collectionViewLayout = layout
        collection.backgroundColors = [.underPageBackgroundColor]
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.allowsEmptySelection = true
        collection.dataSource = self
        collection.delegate = self
        collection.register(PageGridCellItem.self, forItemWithIdentifier: PageGridCellItem.reuseID)
        collection.registerForDraggedTypes([Self.pageIDsType])
        collection.setDraggingSourceOperationMask(.move, forLocal: true)
        collection.contextMenuProvider = { [weak self] event in self?.contextMenu(for: event) }

        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .underPageBackgroundColor
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(schedulePrefetch),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)

        let divider = NSBox()
        divider.boxType = .separator

        let bar = NSView()
        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        summaryLabel.textColor = .secondaryLabelColor

        let buttonSpecs: [(String, String, Selector)] = [
            ("Rotate Left", "rotate.left", #selector(rotateLeftAction)),
            ("Rotate Right", "rotate.right", #selector(rotateRightAction)),
            ("Duplicate", "plus.square.on.square", #selector(duplicateAction)),
            ("Insert Blank Page", "doc.badge.plus", #selector(insertBlankAction)),
            ("Extract Selected…", "arrow.up.doc", #selector(extractAction)),
            ("Delete Selected", "trash", #selector(deleteAction))
        ]
        actionButtons = buttonSpecs.map { title, symbol, action in
            let btn = NSButton(title: title, target: self, action: action)
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            btn.imagePosition = .imageOnly
            btn.bezelStyle = .accessoryBarAction
            btn.controlSize = .small
            btn.toolTip = title
            btn.setAccessibilityLabel(title)
            return btn
        }
        deleteButton = actionButtons.last

        sizeSlider.controlSize = .small
        sizeSlider.target = self
        sizeSlider.action = #selector(sliderChanged)
        sizeSlider.widthAnchor.constraint(equalToConstant: 96).isActive = true
        sizeSlider.setAccessibilityLabel("Thumbnail grid size")

        let done = NSButton(title: "Done", target: self, action: #selector(doneAction))
        done.bezelStyle = .rounded
        done.controlSize = .small

        let stackViews: [NSView] = [summaryLabel] + actionButtons + [NSView(), sizeSlider, done]
        let barStack = NSStackView(views: stackViews)
        barStack.spacing = 6
        barStack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        bar.fill(with: barStack)

        for item in [scroll, divider, bar] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(item)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            divider.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 32)
        ])
        updateToolbarState()
    }

    func configure(session: DocumentSession?, thumbnails: ThumbnailSidebarViewController) {
        self.session = session
        self.thumbnailProvider = thumbnails
        reload()
    }

    func reload(selecting pageIndex: Int? = nil) {
        guard isViewLoaded else { return }
        collection.reloadData()
        if let pageIndex, let count = session?.document.pageCount, (0..<count).contains(pageIndex) {
            let path = IndexPath(item: pageIndex, section: 0)
            collection.selectionIndexPaths = [path]
            collection.scrollToItems(at: [path], scrollPosition: .centeredVertically)
        }
        updateToolbarState()
        schedulePrefetch()
    }

    func refreshPages(_ pageIDs: Set<PageID>) {
        guard isViewLoaded, let session else { return }
        let paths = Set(pageIDs.compactMap { session.identities.index(of: $0) }.map { IndexPath(item: $0, section: 0) })
        if !paths.isEmpty { collection.reloadItems(at: paths) }
    }

    func stopPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
    }

    private func updateItemSize() {
        layout.itemSize = NSSize(width: cardWidth, height: (cardWidth * 1.28 + 26).rounded())
    }

    @objc private func sliderChanged() {
        cardWidth = CGFloat(sizeSlider.doubleValue.rounded())
        updateItemSize()
        layout.invalidateLayout()
        collection.reloadData()
        schedulePrefetch()
    }

    @objc private func doneAction() { onCloseGrid?() }
    @objc private func rotateLeftAction() { trigger(.rotateLeft) }
    @objc private func rotateRightAction() { trigger(.rotateRight) }
    @objc private func duplicateAction() { trigger(.duplicate) }
    @objc private func insertBlankAction() { trigger(.insertBlankAfter) }
    @objc private func extractAction() { trigger(.extract) }
    @objc private func deleteAction() { trigger(.delete) }

    private func trigger(_ action: BatchAction, overrideIDs: [PageID]? = nil) {
        let ids = overrideIDs ?? selectedPageIDs
        if action == .insertBlankAfter {
            onBatchAction?(action, ids)
            return
        }
        guard !ids.isEmpty else { return }
        onBatchAction?(action, ids)
    }

    private func updateToolbarState() {
        guard isViewLoaded else { return }
        let total = session?.document.pageCount ?? 0
        let selectedCount = collection.selectionIndexPaths.count
        if selectedCount > 0 {
            summaryLabel.stringValue = "\(selectedCount) of \(total) selected"
        } else {
            summaryLabel.stringValue = total == 1 ? "1 page" : "\(total) pages"
        }
        for btn in actionButtons {
            if btn.action == #selector(insertBlankAction) {
                btn.isEnabled = total > 0
            } else if btn === deleteButton {
                btn.isEnabled = selectedCount > 0 && selectedCount < total
            } else {
                btn.isEnabled = selectedCount > 0
            }
        }
    }

    private func thumbnailRequest(at index: Int) -> ThumbnailRequest? {
        guard let worker = thumbnailProvider?.worker, let session,
              let id = session.identities.id(at: index),
              let page = session.document.page(at: index) else { return nil }
        let size = InteractivePDFView.displaySize(of: page)
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let backing = view.window?.backingScaleFactor ?? 1
        let maxW = max(60, cardWidth - 20)
        let maxH = max(80, cardWidth * 1.28 - 20)
        let scale = min(maxW / size.width, maxH / size.height) * backing
        let key = ThumbnailKey(revision: worker.revision, pageID: id, rotation: page.rotation,
                               pixelWidth: max(1, Int((size.width * scale).rounded())),
                               pixelHeight: max(1, Int((size.height * scale).rounded())))
        return ThumbnailRequest(key: key, pageIndex: index)
    }

    @objc func schedulePrefetch() {
        guard isViewLoaded, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let worker = thumbnailProvider?.worker, let total = session?.document.pageCount, total > 0 else { return }
        let visible = collection.indexPathsForVisibleItems().map(\.item).sorted()
        guard let first = visible.first, let last = visible.last else { return }
        let paddedStart = max(0, first - 4)
        let paddedEnd = min(total - 1, last + 8)
        let visibleSet = Set(visible)
        let ordered = visible + (paddedStart...paddedEnd).filter { !visibleSet.contains($0) }
        let requests = ordered.compactMap { thumbnailRequest(at: $0) }
        prefetchTask?.cancel()
        prefetchTask = Task {
            guard !Task.isCancelled else { return }
            await worker.prefetch(requests)
        }
    }

    // MARK: - NSCollectionViewDataSource

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        session?.document.pageCount ?? 0
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: PageGridCellItem.reuseID, for: indexPath) as! PageGridCellItem
        let row = indexPath.item
        item.configure(pageIndex: row, image: nil)
        item.onDoubleClick = { [weak self] idx in self?.onOpenPage?(idx) }
        guard let worker = thumbnailProvider?.worker, let req = thumbnailRequest(at: row) else { return item }
        item.key = req.key
        let scale = view.window?.backingScaleFactor ?? 1
        if let live = thumbnailProvider?.liveThumbnail(
            for: req.key.pageID, pixelWidth: req.key.pixelWidth, pixelHeight: req.key.pixelHeight, backingScale: scale
        ) {
            item.setThumbnail(live)
            return item
        }
        item.task = Task { [weak item] in
            guard let cgImage = try? await worker.image(for: req), !Task.isCancelled, item?.key == req.key else { return }
            let size = NSSize(width: CGFloat(cgImage.width) / scale, height: CGFloat(cgImage.height) / scale)
            item?.setThumbnail(NSImage(cgImage: cgImage, size: size))
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        (item as? PageGridCellItem)?.task?.cancel()
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        updateToolbarState()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        updateToolbarState()
    }

    // MARK: - Drag Reorder

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard let id = session?.identities.id(at: indexPath.item) else { return nil }
        let pb = NSPasteboardItem()
        pb.setString(id.rawValue.uuidString, forType: Self.pageIDsType)
        return pb
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard (draggingInfo.draggingSource as? NSCollectionView) === collection,
              let items = draggingInfo.draggingPasteboard.pasteboardItems, !items.isEmpty else { return [] }
        dropOperation.pointee = .before
        return .move
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        guard let session,
              let items = draggingInfo.draggingPasteboard.pasteboardItems else { return false }
        let dragged: [PageID] = items.compactMap {
            $0.string(forType: Self.pageIDsType).flatMap(UUID.init(uuidString:)).map(PageID.init(rawValue:))
        }
        let draggedSet = Set(dragged)
        let before = session.identities.pageIDs
        let orderedDragged = before.filter { draggedSet.contains($0) }
        guard !orderedDragged.isEmpty else { return false }
        let remaining = before.filter { !draggedSet.contains($0) }
        let rawIndex = min(max(0, indexPath.item), before.count)
        let adjusted = before.prefix(rawIndex).filter { !draggedSet.contains($0) }.count
        var after = remaining
        after.insert(contentsOf: orderedDragged, at: adjusted)
        guard after != before else { return false }
        do {
            try session.apply(.reorderPages(before: before, after: after))
            let newPaths = Set((adjusted..<(adjusted + orderedDragged.count)).map { IndexPath(item: $0, section: 0) })
            collection.reloadData()
            collection.selectionIndexPaths = newPaths
            updateToolbarState()
            return true
        } catch {
            view.window?.presentError(error)
            return false
        }
    }

    // MARK: - Context Menu

    private func contextMenu(for event: NSEvent) -> NSMenu? {
        guard let session else { return nil }
        let point = collection.convert(event.locationInWindow, from: nil)
        guard let path = collection.indexPathForItem(at: point),
              let clickedID = session.identities.id(at: path.item) else { return nil }
        if !collection.selectionIndexPaths.contains(path) {
            collection.selectionIndexPaths = [path]
            updateToolbarState()
        }
        let ids = selectedPageIDs.isEmpty ? [clickedID] : selectedPageIDs
        let count = ids.count
        let suffix = count == 1 ? "Page" : "\(count) Pages"
        let menu = NSMenu()
        menu.autoenablesItems = false

        func add(_ title: String, enabled: Bool = true, handler: @escaping () -> Void) {
            let item = BlockMenuItem(title: title, handler: handler)
            item.isEnabled = enabled
            menu.addItem(item)
        }

        if count == 1 {
            add("Open Page \(path.item + 1)") { [weak self] in self?.onOpenPage?(path.item) }
            menu.addItem(.separator())
        }
        add("Rotate \(suffix) Right (90°)") { [weak self] in self?.trigger(.rotateRight, overrideIDs: ids) }
        add("Rotate \(suffix) Left (90°)") { [weak self] in self?.trigger(.rotateLeft, overrideIDs: ids) }
        add("Duplicate \(suffix)") { [weak self] in self?.trigger(.duplicate, overrideIDs: ids) }
        menu.addItem(.separator())
        add("Insert Blank Page After") { [weak self] in self?.trigger(.insertBlankAfter, overrideIDs: [ids.last ?? clickedID]) }
        add("Insert PDF After Page…") { [weak self] in self?.trigger(.insertPDFAfter, overrideIDs: [ids.last ?? clickedID]) }
        add("Extract \(suffix)…") { [weak self] in self?.trigger(.extract, overrideIDs: ids) }
        menu.addItem(.separator())
        add("Delete \(suffix)", enabled: ids.count < session.document.pageCount) { [weak self] in
            self?.trigger(.delete, overrideIDs: ids)
        }
        return menu
    }
}

private final class BlockMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() { handler() }
}
