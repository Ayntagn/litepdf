import AppKit
import DocumentStore
import PDFKit
import ReaderCore

extension InteractivePDFView {
    func bookmarkLocation(in session: DocumentSession) -> (anchor: PageAnchor, selection: String?)? {
        guard document === session.document, let page = currentPage, let id = session.identities.id(for: page) else {
            return nil
        }
        let pageRect = convert(page.bounds(for: displayBox), from: page)
        let viewport = documentView?.enclosingScrollView?.contentView
        let visible = viewport.map { convert($0.bounds, from: $0) } ?? visibleRect
        let intersection = pageRect.intersection(visible)
        let rect = intersection.isEmpty ? pageRect : intersection
        let topLeft = CGPoint(x: rect.minX, y: isFlipped ? rect.minY : rect.maxY)
        let anchor = PageAnchor(pageID: id, point: convert(topLeft, to: page), zoom: scaleFactor)
        return (anchor, currentSelection?.string)
    }
}

final class BookmarkSidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate,
                                           NSMenuItemValidation {
    private final class Item: NSObject {
        let id: UUID
        var isOpen: Bool
        let children: [Item]
        var title: String
        let anchor: PageAnchor?
        let isFolder: Bool

        init(_ node: OutlineNode) {
            id = node.id
            isOpen = node.isOpen
            children = node.children.map(Item.init)
            title = node.title
            anchor = node.anchor
            isFolder = node.isFolder
        }
    }

    var onAnchor: ((PageAnchor) -> Void)?
    var currentBookmark: (() -> (anchor: PageAnchor, selection: String?)?)?
    let outline = BookmarkOutlineView()
    private static let nodeType = NSPasteboard.PasteboardType("dev.litepdf.outline-node-id")
    private let empty = NSTextField(labelWithString: "No bookmarks")
    private weak var session: DocumentSession?
    private var displayedNodes: [OutlineNode] = []
    private var pageOrder: [PageID] = []
    private var roots: [Item] = []
    private var synchronizing = false
    private var collapsingItem: Item?
    private var dragging = false
    private var buttons: [NSButton] = []

    var selectedID: UUID? { selectedItem?.id }
    private var selectedItem: Item? {
        guard outline.selectedRow >= 0 else { return nil }
        return outline.item(atRow: outline.selectedRow) as? Item
    }

    var canIndent: Bool {
        guard let id = selectedID, let position = session?.outlineNodes.location(of: id) else { return false }
        return position.index > 0
    }

    var canOutdent: Bool {
        guard let id = selectedID else { return false }
        return session?.outlineNodes.location(of: id)?.parent != nil
    }

    override func loadView() {
        let scroll = sidebarScrollView(for: outline, title: "Bookmarks")
        outline.outlineTableColumn = outline.tableColumns.first
        outline.autoresizesOutlineColumn = false
        outline.indentationPerLevel = 13
        outline.rowHeight = 26
        outline.dataSource = self
        outline.delegate = self
        outline.editor = self
        outline.target = self
        outline.doubleAction = #selector(renameBookmark(_:))
        outline.registerForDraggedTypes([Self.nodeType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)

        let actions: [(String, String, Selector)] = [
            ("Add Bookmark", "plus", #selector(addBookmark(_:))),
            ("Add Folder", "folder.badge.plus", #selector(addFolder(_:))),
            ("Indent", "increase.indent", #selector(indentBookmark(_:))),
            ("Outdent", "decrease.indent", #selector(outdentBookmark(_:))),
            ("Delete", "trash", #selector(deleteBookmark(_:)))
        ]
        buttons = actions.map { title, symbol, action in
            let button = NSButton(title: title, target: self, action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.imagePosition = .imageOnly
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.toolTip = title
            button.setAccessibilityLabel(title)
            return button
        }
        let bar = NSStackView(views: [buttons[0], buttons[1], NSView(), buttons[2], buttons[3], buttons[4]])
        bar.spacing = 3
        bar.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        let divider = NSBox()
        divider.boxType = .separator
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 12)
        view = NSView()
        for child in [scroll, divider, bar, empty] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bar.topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            empty.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])
        reload(preserving: nil)
    }

    func display(_ session: DocumentSession) {
        let sameDocument = self.session === session
        guard !sameDocument || displayedNodes != session.outlineNodes || pageOrder != session.identities.pageIDs else {
            return
        }
        if isViewLoaded { _ = commitEditing() }
        let selection = sameDocument ? selectedID : nil
        self.session = session
        displayedNodes = session.outlineNodes
        pageOrder = session.identities.pageIDs
        roots = displayedNodes.map(Item.init)
        if isViewLoaded { reload(preserving: selection) }
    }

    private func reload(preserving id: UUID?) {
        synchronizing = true
        outline.reloadData()
        restoreDisclosure(roots)
        select(id)
        synchronizing = false
        empty.isHidden = !roots.isEmpty
        updateButtons()
    }

    private func restoreDisclosure(_ items: [Item]) {
        for item in items where !item.children.isEmpty {
            if item.isOpen {
                outline.expandItem(item)
                restoreDisclosure(item.children)
            } else {
                outline.collapseItem(item)
            }
        }
    }

    private func select(_ id: UUID?) {
        guard let id,
              let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? Item)?.id == id })
        else {
            outline.deselectAll(nil)
            return
        }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    private func selectAfterEdit(_ id: UUID) {
        synchronizing = true
        select(id)
        synchronizing = false
        if outline.selectedRow >= 0 { outline.scrollRowToVisible(outline.selectedRow) }
        updateButtons()
    }

    @discardableResult
    private func edit(_ change: (inout [OutlineNode]) throws -> Void, reload: Bool = true) -> Bool {
        guard let session, !reload || commitEditing() else { return false }
        let before = session.outlineNodes
        var after = before
        do {
            try change(&after)
            guard after != before else { return false }
            try session.apply(.replaceOutline(before: before, after: after))
            if reload { display(session) } else { displayedNodes = after }
            return true
        } catch {
            view.window?.presentError(error)
            return false
        }
    }

    @objc func addBookmark(_ sender: Any?) { add(folder: false, asChild: false) }
    @objc func addFolder(_ sender: Any?) { add(folder: true, asChild: false) }
    @objc func addChildBookmark(_ sender: Any?) { add(folder: false, asChild: true) }
    @objc func addChildFolder(_ sender: Any?) { add(folder: true, asChild: true) }

    private func add(folder: Bool, asChild: Bool) {
        guard let session else { return }
        let new: OutlineNode
        if folder {
            new = OutlineNode(title: "New Folder", isOpen: true)
        } else {
            guard let destination = currentBookmark?(),
                  let index = session.identities.index(of: destination.anchor.pageID) else { return }
            let text = destination.selection?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            new = OutlineNode(title: text.isEmpty ? "Page \(index + 1)" : text, anchor: destination.anchor)
        }
        let selected = selectedItem
        if edit({ tree in
            if let selected, asChild || selected.isFolder {
                try tree.insert(new, under: selected.id)
                try tree.setOpen(true, for: selected.id)
            } else if let selected, let location = tree.location(of: selected.id) {
                try tree.insert(new, under: location.parent, at: location.index + 1)
            } else {
                try tree.insert(new)
            }
        }) {
            selectAfterEdit(new.id)
            renameBookmark(nil)
        }
    }

    @objc func renameBookmark(_ sender: Any?) {
        let row = outline.selectedRow
        guard row >= 0, outline.window != nil,
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? BookmarkCell else { return }
        cell.beginRenaming(in: outline)
    }

    @discardableResult
    override func commitEditing() -> Bool {
        let row = outline.selectedRow
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? BookmarkCell,
              cell.textField?.currentEditor() != nil, let window = outline.window else { return true }
        return window.makeFirstResponder(outline)
    }

    @objc func updateDestination(_ sender: Any?) {
        guard let id = selectedID, let destination = currentBookmark?() else { return }
        edit { try $0.setDestination(destination.anchor, for: id) }
    }

    @objc func indentBookmark(_ sender: Any?) {
        guard canIndent, let id = selectedID else { return }
        if edit({ tree in
            try tree.indent(id)
            if let parent = tree.location(of: id)?.parent { try tree.setOpen(true, for: parent) }
        }) { selectAfterEdit(id) }
    }

    @objc func outdentBookmark(_ sender: Any?) {
        guard canOutdent, let id = selectedID else { return }
        if edit({ try $0.outdent(id) }) { selectAfterEdit(id) }
    }

    @objc func deleteBookmark(_ sender: Any?) {
        guard let id = selectedID else { return }
        edit { _ = try $0.remove(id) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? Item)?.children ?? roots).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Item)?.children ?? roots)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("bookmark")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? BookmarkCell ?? BookmarkCell()
        cell.identifier = identifier
        let page = item.anchor.flatMap { session?.identities.index(of: $0.pageID) }
        cell.configure(id: item.id, title: item.title, folder: item.isFolder, pageIndex: page)
        cell.onRename = { [weak self] id, title in
            guard let self, session?.outlineNodes.find(id)?.title == item.title else { return false }
            // AppKit can end field editing inside reloadData. Update this row in place.
            guard edit({ try $0.rename(id, to: title) }, reload: false) else { return false }
            item.title = title
            return true
        }
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !synchronizing else { return }
        updateButtons()
        if let anchor = selectedItem?.anchor { onAnchor?(anchor) }
    }

    func outlineViewItemDidExpand(_ notification: Notification) { disclosure(notification, open: true) }
    func outlineViewItemWillCollapse(_ notification: Notification) {
        if !synchronizing, !dragging, collapsingItem == nil { collapsingItem = notification.userInfo?["NSObject"] as? Item }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        // AppKit also collapses the visible descendants. Keep their saved state for the next expansion.
        guard let item = notification.userInfo?["NSObject"] as? Item, item === collapsingItem else { return }
        collapsingItem = nil
        disclosure(notification, open: false)
    }

    private func disclosure(_ notification: Notification, open: Bool) {
        // NSOutlineView.h identifies the expanded or collapsed object with the "NSObject" userInfo key.
        guard !synchronizing, !dragging, let item = notification.userInfo?["NSObject"] as? Item else { return }
        if item.isOpen != open, edit({ try $0.setOpen(open, for: item.id) }, reload: false) {
            item.isOpen = open
        }
        if open {
            synchronizing = true
            restoreDisclosure(item.children)
            synchronizing = false
        }
        updateButtons()
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let item = item as? Item else { return nil }
        let token = NSPasteboardItem()
        token.setString(item.id.uuidString, forType: Self.nodeType)
        return token
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        dragging = true
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = false
        synchronizing = true
        restoreDisclosure(roots)
        synchronizing = false
    }

    private func draggedID(_ info: NSDraggingInfo) -> UUID? {
        guard (info.draggingSource as? NSOutlineView) === outline,
              let token = info.draggingPasteboard.string(forType: Self.nodeType) else { return nil }
        return UUID(uuidString: token)
    }

    private func insertionIndex(for id: UUID, under parent: UUID?, proposed: Int) -> Int? {
        guard let tree = session?.outlineNodes, let source = tree.location(of: id) else { return nil }
        let children: [OutlineNode]
        if let parent {
            guard parent != id, let node = tree.find(parent), tree.find(id)?.children.find(parent) == nil else { return nil }
            children = node.children
        } else {
            children = tree
        }
        let index = proposed == NSOutlineViewDropOnItemIndex ? children.count : proposed
        guard (0...children.count).contains(index) else { return nil }
        // AppKit indexes the gap in the original siblings. OutlineNode.move indexes the detached tree.
        let final = source.parent == parent && source.index < index ? index - 1 : index
        return final
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard let id = draggedID(info) else { return [] }
        let point = outlineView.convert(info.draggingLocation, from: nil)
        let row = outlineView.row(at: point)
        if row >= 0, let target = outlineView.item(atRow: row) as? Item, target.children.isEmpty {
            // The middle of a leaf row accepts children too. Its upper and lower edges remain sibling gaps.
            let bounds = outlineView.rect(ofRow: row)
            if bounds.insetBy(dx: 0, dy: bounds.height * 0.25).contains(point) {
                guard insertionIndex(for: id, under: target.id, proposed: NSOutlineViewDropOnItemIndex) != nil else { return [] }
                outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
                return .move
            }
        }
        guard insertionIndex(for: id, under: (item as? Item)?.id, proposed: index) != nil else { return [] }
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let id = draggedID(info) else { return false }
        return moveBookmark(id, under: (item as? Item)?.id, proposedIndex: index)
    }

    @discardableResult
    func moveBookmark(_ id: UUID, under parent: UUID?, proposedIndex: Int) -> Bool {
        guard let index = insertionIndex(for: id, under: parent, proposed: proposedIndex) else { return false }
        let changed = edit { tree in
            try tree.move(id, under: parent, at: index)
            // A spring-loaded drop can reach a descendant of more than one previously closed branch.
            var ancestor = parent
            while let id = ancestor {
                try tree.setOpen(true, for: id)
                ancestor = tree.location(of: id)?.parent
            }
        }
        if changed { selectAfterEdit(id) }
        return changed
    }

    fileprivate func contextMenu(at row: Int) -> NSMenu? {
        guard (0..<outline.numberOfRows).contains(row) else { return nil }
        // A contextual click chooses the item to edit without navigating away from the current PDF destination.
        synchronizing = true
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        synchronizing = false
        updateButtons()
        let menu = NSMenu()
        let items: [(String, Selector)] = [
            ("Add Child Bookmark", #selector(addChildBookmark(_:))), ("Add Child Folder", #selector(addChildFolder(_:))),
            ("Rename", #selector(renameBookmark(_:))), ("Update Destination to Current View", #selector(updateDestination(_:))),
            ("Indent", #selector(indentBookmark(_:))), ("Outdent", #selector(outdentBookmark(_:))),
            ("Delete", #selector(deleteBookmark(_:)))
        ]
        for (title, action) in items {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }

    private func enabled(_ action: Selector?) -> Bool {
        switch action {
        case #selector(addBookmark(_:)): return !pageOrder.isEmpty
        case #selector(addFolder(_:)): return session != nil
        case #selector(indentBookmark(_:)): return canIndent
        case #selector(outdentBookmark(_:)): return canOutdent
        case #selector(addChildBookmark(_:)), #selector(updateDestination(_:)): return selectedID != nil && !pageOrder.isEmpty
        default: return selectedID != nil
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { enabled(menuItem.action) }

    private func updateButtons() {
        for button in buttons { button.isEnabled = enabled(button.action) }
    }
}

final class BookmarkOutlineView: NSOutlineView {
    weak var editor: BookmarkSidebarViewController?

    override func shouldCollapseAutoExpandedItems(forDeposited deposited: Bool) -> Bool { !deposited }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           editor?.selectedID != nil {
            switch event.keyCode {
            case 36, 76: editor?.renameBookmark(nil); return
            case 51, 117: editor?.deleteBookmark(nil); return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        editor?.contextMenu(at: row(at: convert(event.locationInWindow, from: nil)))
    }
}

private final class BookmarkCell: NSTableCellView, NSTextFieldDelegate {
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private var nodeID: UUID?
    private var originalTitle = ""
    private weak var editingOutline: NSOutlineView?
    var onRename: ((UUID, String) -> Bool)?

    init() {
        super.init(frame: .zero)
        textField = name
        imageView = icon
        icon.contentTintColor = .secondaryLabelColor
        name.font = .systemFont(ofSize: 12)
        name.lineBreakMode = .byTruncatingTail
        name.usesSingleLineMode = true
        name.delegate = self
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        badge.textColor = .secondaryLabelColor
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let stack = NSStackView(views: [icon, name, badge])
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 4)
        fill(with: stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15), icon.heightAnchor.constraint(equalToConstant: 15)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(id: UUID, title: String, folder: Bool, pageIndex: Int?) {
        nodeID = id
        originalTitle = title
        name.stringValue = title
        name.isEditable = false
        toolTip = title
        icon.image = NSImage(systemSymbolName: folder ? "folder" : "bookmark", accessibilityDescription: nil)
        badge.stringValue = pageIndex.map { "p. \($0 + 1)" } ?? ""
        badge.isHidden = pageIndex == nil
    }

    func beginRenaming(in outline: NSOutlineView) {
        guard let window else { return }
        editingOutline = outline
        name.isEditable = true
        window.makeFirstResponder(name)
        name.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        textView.string = originalTitle
        window?.makeFirstResponder(editingOutline)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let nodeID, name.isEditable else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        name.isEditable = false
        if !title.isEmpty, title != originalTitle, onRename?(nodeID, title) == true {
            originalTitle = title
            toolTip = title
        }
        name.stringValue = originalTitle
    }
}
