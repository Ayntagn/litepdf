import AppKit
import CoreImage
import DocumentStore
import PDFKit
import PDFKitEngine
import ReaderCore

enum ReadingTheme: Int, CaseIterable {
    case light = 0
    case sepia = 1
    case darkInvert = 2

    var title: String {
        switch self {
        case .light: "Light (Default)"
        case .sepia: "Sepia"
        case .darkInvert: "Night (Dark Invert)"
        }
    }
}

final class InteractivePDFView: PDFView, @preconcurrency PDFPageOverlayViewProvider, NSPopoverDelegate {
    enum Fit { case width, page }
    private var fitMode: Fit? = .width
    var activeFitMode: Fit? { fitMode }
    private weak var searchSelection: PDFSelection?
    private weak var session: DocumentSession?
    private(set) var selectedAnnotation: AnnotationRecord.Reference?
    var selectedAnnotationID: String? { selectedAnnotation?.id }
    var onAnnotationSelection: ((String?) -> Void)?
    var onAddBookmarkFromSelection: (() -> Void)?
    var onToolChange: ((AnnotationTool) -> Void)?
    var onPanModeChange: ((Bool) -> Void)?
    var onBeforeExternalJump: ((PageAnchor, PageID) -> Void)?
    var annotationColor: AnnotationColor = .yellow
    var readingTheme: ReadingTheme = .light {
        didSet {
            guard oldValue != readingTheme else { return }
            applyReadingTheme()
        }
    }
    var isPanMode = false {
        didSet {
            guard oldValue != isPanMode else { return }
            if isPanMode {
                endGesture()
                select(nil)
            }
            window?.invalidateCursorRects(for: self)
            onPanModeChange?(isPanMode)
        }
    }
    private var panOrigin: (windowPoint: NSPoint, scrollOrigin: NSPoint)?
    private var spacePanning = false
    var tool: AnnotationTool = .select {
        didSet {
            guard oldValue != tool else { return }
            if tool != .select && isPanMode { isPanMode = false }
            endGesture()
            invalidateOverlay(on: selectedAnnotation?.pageID)
            onToolChange?(tool)
        }
    }
    private var gesture: CanvasGesture?
    private var ownsMouseSequence = false
    private let overlays = NSMapTable<PDFPage, AnnotationPageOverlay>.weakToWeakObjects()
    private var editorPopover: NSPopover?
    private var editor: AnnotationEditorViewController?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        displayBox = .cropBox
        backgroundColor = .underPageBackgroundColor
        interpolationQuality = .high
        minScaleFactor = 0.05
        maxScaleFactor = 16
        autoScales = true
        pageOverlayViewProvider = self
    }

    required init?(coder: NSCoder) { nil }

    func display(_ session: DocumentSession) {
        closeEditor()
        endGesture()
        ownsMouseSequence = false
        panOrigin = nil
        select(nil)
        self.session = session
        document = session.document
        if readingTheme != .light { applyReadingTheme() }
    }

    func setMode(_ mode: PDFDisplayMode) {
        let page = currentPage
        displayMode = mode
        if let page { go(to: page) }
        applyFit()
    }

    func fit(_ mode: Fit) {
        fitMode = mode
        applyFit()
    }

    func changeZoom(_ steps: Int) {
        fitMode = nil
        autoScales = false
        if steps == 0 { scaleFactor = 1 }
        else if steps > 0 { zoomIn(nil) }
        else { zoomOut(nil) }
    }

    override func magnify(with event: NSEvent) {
        fitMode = nil
        super.magnify(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { applyFit() }
    }

    func applyFit() {
        guard let fitMode, let document, let page = currentPage else { return }
        let available = documentView?.enclosingScrollView?.contentSize ?? bounds.size
        var size = Self.displaySize(of: page)
        let isTwoUp = displayMode == .twoUp || displayMode == .twoUpContinuous
        if isTwoUp {
            let index = document.index(for: page)
            guard (0..<document.pageCount).contains(index) else { return }
            if displaysAsBook && index == 0 {
                size = Self.displaySize(of: page)
            } else {
                let leftIndex = displaysAsBook ? ((index - 1) / 2) * 2 + 1 : (index / 2) * 2
                guard leftIndex < document.pageCount, let left = document.page(at: leftIndex) else { return }
                size = Self.displaySize(of: left)
                if leftIndex + 1 < document.pageCount, let right = document.page(at: leftIndex + 1) {
                    let rightSize = Self.displaySize(of: right)
                    size.width += rightSize.width + 12
                    size.height = max(size.height, rightSize.height)
                }
            }
        }
        guard size.width > 0, size.height > 0, available.width > 24, available.height > 24 else { return }
        let horizontal = (available.width - 24) / size.width
        let vertical = (available.height - 24) / size.height
        let factor = max(minScaleFactor, min(maxScaleFactor, fitMode == .width ? horizontal : min(horizontal, vertical)))
        if abs(scaleFactor - factor) > 0.002 {
            autoScales = false
            scaleFactor = factor
        }
    }

    func setBookMode(_ enabled: Bool) {
        let page = currentPage
        displaysAsBook = enabled
        if let page { go(to: page) }
        applyFit()
    }

    func setZoomLevel(_ factor: CGFloat) {
        fitMode = nil
        autoScales = false
        scaleFactor = min(maxScaleFactor, max(minScaleFactor, factor))
    }

    private func applyReadingTheme() {
        wantsLayer = true
        let target = documentView ?? self
        target.wantsLayer = true
        switch readingTheme {
        case .light:
            target.contentFilters = []
            backgroundColor = .underPageBackgroundColor
        case .sepia:
            if let matrix = CIFilter(name: "CIColorMatrix") {
                matrix.setDefaults()
                matrix.setValue(CIVector(x: 0.98, y: 0, z: 0, w: 0), forKey: "inputRVector")
                matrix.setValue(CIVector(x: 0, y: 0.93, z: 0, w: 0), forKey: "inputGVector")
                matrix.setValue(CIVector(x: 0, y: 0, z: 0.82, w: 0), forKey: "inputBVector")
                target.contentFilters = [matrix]
            }
            backgroundColor = NSColor(srgbRed: 0.88, green: 0.84, blue: 0.76, alpha: 1)
        case .darkInvert:
            var filters: [CIFilter] = []
            if let invert = CIFilter(name: "CIColorInvert") { filters.append(invert) }
            if let hue = CIFilter(name: "CIHueAdjust") {
                hue.setValue(CGFloat.pi, forKey: kCIInputAngleKey)
                filters.append(hue)
            }
            target.contentFilters = filters
            backgroundColor = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        }
    }

    static func displaySize(of page: PDFPage) -> CGSize {
        let size = page.bounds(for: .cropBox).size
        return page.rotation.isMultiple(of: 180) ? size : CGSize(width: size.height, height: size.width)
    }

    func reveal(_ anchor: PageAnchor, on page: PDFPage) {
        if let zoom = anchor.zoom, zoom.isFinite, zoom > 0 {
            fitMode = nil
            autoScales = false
            scaleFactor = min(maxScaleFactor, max(minScaleFactor, zoom))
        }
        if let point = anchor.point {
            go(to: PDFDestination(page: page, at: point))
        } else {
            go(to: page)
        }
    }

    func reveal(_ hit: SearchHit, allHitsOnPage: [SearchHit] = [], on page: PDFPage) {
        let exact = hit.matchRange.flatMap { page.selection(for: $0) }
        guard let selection = exact ?? page.selection(for: hit.matchBounds) else {
            go(to: hit.matchBounds, on: page)
            return
        }
        var highlights: [PDFSelection] = []
        for other in allHitsOnPage where other.id != hit.id {
            if let sel = other.matchRange.flatMap({ page.selection(for: $0) }) ?? page.selection(for: other.matchBounds) {
                sel.color = NSColor.systemYellow.withAlphaComponent(0.32)
                highlights.append(sel)
            }
        }
        selection.color = NSColor.systemOrange.withAlphaComponent(0.62)
        highlights.append(selection)
        highlightedSelections = highlights
        go(to: selection)
        setCurrentSelection(selection, animate: false)
        searchSelection = currentSelection
    }

    func clearSearchHighlight() {
        highlightedSelections = nil
        if let searchSelection, currentSelection === searchSelection { clearSelection() }
        searchSelection = nil
    }
}

private final class CanvasGesture {
    enum Operation {
        case markup(AnnotationKind), create(AnnotationKind), move(AnnotationRecord), resize(AnnotationRecord, AnnotationHandle)

        var original: AnnotationRecord? {
            switch self {
            case .move(let record), .resize(let record, _): record
            case .create, .markup: nil
            }
        }
    }

    let operation: Operation
    let pageID: PageID
    let start: CGPoint
    let id = UUID().uuidString
    let color: RGBAColor
    let ink: InkStroke?
    var dragged = false
    var preview: AnnotationRecord?
    var hiddenOriginal: PDFAnnotation?

    init(_ operation: Operation, pageID: PageID, start: CGPoint, color: RGBAColor) {
        self.operation = operation
        self.pageID = pageID
        self.start = start
        self.color = color
        if case .create(.ink) = operation { ink = InkStroke(at: start) } else { ink = nil }
    }
}

extension InteractivePDFView {
    private var selectedRecord: AnnotationRecord? {
        guard let session, let selectedAnnotation else { return nil }
        return session.annotationsByPage[selectedAnnotation.pageID]?.first { $0.id == selectedAnnotation.id }
    }

    func selectAnnotation(_ id: String?, on pageID: PageID? = nil, reveal: Bool = false) {
        guard let id, let session else { select(nil); return }
        let record: AnnotationRecord?
        if let pageID {
            record = session.annotationsByPage[pageID]?.first { $0.id == id }
        } else {
            record = selectedRecord.flatMap { $0.id == id ? $0 : nil }
                ?? session.identities.pageIDs.lazy.compactMap { page in session.annotationsByPage[page]?.first { $0.id == id } }.first
        }
        if reveal, let record, let page = session.identities.page(for: record.pageID) {
            tool = .select
            go(to: record.bounds, on: page)
        }
        select(record)
    }

    private func select(_ record: AnnotationRecord?) {
        guard selectedAnnotation != record?.reference else { return }
        closeEditor()
        invalidateOverlay(on: selectedAnnotation?.pageID)
        selectedAnnotation = record?.reference
        invalidateOverlay(on: selectedAnnotation?.pageID)
        onAnnotationSelection?(selectedAnnotationID)
    }

    func refreshAnnotations() {
        if let original = gesture?.operation.original, original != selectedRecord { endGesture() }
        if let record = selectedRecord {
            editor?.refresh(record)
            invalidateOverlay(on: record.pageID)
        } else {
            select(nil)
        }
        for page in visiblePages { annotationsChanged(on: page) }
    }

    /// PDFDocumentView forwards page mouse events to its PDFView. Unhandled events retain PDFKit's
    /// native text selection, links and widgets. PDFView.h documents the page/viewport conversions.
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), selectionMenu() != nil {
            rightMouseDown(with: event)
            return
        }
        if isPanMode || spacePanning, let scroll = documentView?.enclosingScrollView {
            panOrigin = (event.locationInWindow, scroll.contentView.bounds.origin)
            NSCursor.closedHand.push()
            ownsMouseSequence = true
            return
        }
        endGesture()
        ownsMouseSequence = false
        let location = convert(event.locationInWindow, from: nil)
        // Record history before clicking an internal PDF GoTo link.
        if tool == .select, let session, let page = page(for: location, nearest: false) {
            let pagePoint = convert(location, to: page)
            if let annot = page.annotation(at: pagePoint), annot.type == "Link",
               let dest = (annot.action as? PDFActionGoTo)?.destination ?? annot.destination,
               let targetPage = dest.page, let targetID = session.identities.id(for: targetPage),
               let origin = bookmarkLocation(in: session)?.anchor {
                onBeforeExternalJump?(origin, targetID)
            }
        }
        if let page = page(for: location, nearest: false),
           beginGesture(at: convert(location, to: page), on: page, clickCount: event.clickCount) {
            ownsMouseSequence = true
            if editorPopover == nil { window?.makeFirstResponder(self) }
            return
        }
        select(nil)
        super.mouseDown(with: event)
    }

    @discardableResult
    func beginGesture(at point: CGPoint, on page: PDFPage, clickCount: Int = 1) -> Bool {
        guard let session, let pageID = session.identities.id(for: page) else { return false }
        closeEditor()
        if let kind = tool.kind {
            select(nil)
            let op: CanvasGesture.Operation
            switch kind {
            case .highlight, .underline, .strikeOut:
                clearSelection()
                op = .markup(kind)
            default: op = .create(kind)
            }
            gesture = CanvasGesture(op, pageID: pageID, start: point.clamped(to: page.bounds(for: displayBox)),
                                    color: annotationColor.color(for: kind))
            return true
        }
        let handleRadius = 6 / scaleFactor
        if clickCount == 1, let record = selectedRecord, record.pageID == pageID,
           let handle = AnnotationGeometry.handle(at: point, in: record, radius: handleRadius) {
            gesture = CanvasGesture(.resize(record, handle), pageID: pageID, start: point, color: record.color)
            return true
        }
        let hit = session.annotationsByPage[pageID]?.last { record in
            AnnotationGeometry.contains(point, in: record, tolerance: 3 / scaleFactor)
                && PDFAnnotationCodec.nativeAnnotation(id: record.id, on: page)?.shouldDisplay == true
        }
        guard let hit else { select(nil); return false }
        clearSelection()
        select(hit)
        if clickCount >= 2 { openEditor(for: hit) }
        else { gesture = CanvasGesture(.move(hit), pageID: pageID, start: point, color: hit.color) }
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        if let panOrigin, let scroll = documentView?.enclosingScrollView {
            let dx = event.locationInWindow.x - panOrigin.windowPoint.x
            let dy = event.locationInWindow.y - panOrigin.windowPoint.y
            let flipped = scroll.documentView?.isFlipped ?? false
            var next = panOrigin.scrollOrigin
            next.x -= dx
            next.y += flipped ? -dy : dy
            let docBounds = scroll.documentView?.bounds ?? .zero
            let clipSize = scroll.contentView.bounds.size
            next.x = max(0, min(next.x, max(0, docBounds.width - clipSize.width)))
            next.y = max(0, min(next.y, max(0, docBounds.height - clipSize.height)))
            scroll.contentView.scroll(to: next)
            scroll.reflectScrolledClipView(scroll.contentView)
            return
        }
        guard ownsMouseSequence else { super.mouseDragged(with: event); return }
        guard gesture != nil else { return }
        _ = documentView?.autoscroll(with: event)
        track(event, finishing: false)
    }

    override func mouseUp(with event: NSEvent) {
        if panOrigin != nil {
            panOrigin = nil
            ownsMouseSequence = false
            NSCursor.pop()
            return
        }
        guard ownsMouseSequence else { super.mouseUp(with: event); return }
        ownsMouseSequence = false
        if gesture != nil { track(event, finishing: true) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isPanMode || spacePanning {
            addCursorRect(bounds, cursor: panOrigin == nil ? .openHand : .closedHand)
        }
    }

    private func track(_ event: NSEvent, finishing: Bool) {
        guard let gesture, let startPage = session?.identities.page(for: gesture.pageID) else { endGesture(); return }
        let location = convert(event.locationInWindow, from: nil)
        let endPage: PDFPage
        if case .markup = gesture.operation { endPage = page(for: location, nearest: true) ?? startPage }
        else { endPage = startPage }
        let point = convert(location, to: endPage)
        if finishing { finishGesture(at: point, on: endPage) }
        else { updateGesture(at: point, on: endPage) }
    }

    func updateGesture(at point: CGPoint, on page: PDFPage) {
        guard let gesture, let session, let source = session.identities.page(for: gesture.pageID) else { return }
        let bounds = source.bounds(for: displayBox)
        let end = point.clamped(to: page.bounds(for: displayBox))
        gesture.dragged = gesture.dragged || page !== source || end.distance(to: gesture.start) * scaleFactor >= 2
        switch gesture.operation {
        case .markup:
            guard gesture.dragged else { return }
            let selection = document?.selection(from: source, at: gesture.start, to: page, at: end)
            setCurrentSelection(selection, animate: false)
        case .create(let kind):
            if let stroke = gesture.ink { stroke.append(end) }
            else {
                gesture.preview = AnnotationGeometry.placement(kind: kind, id: gesture.id, pageID: gesture.pageID,
                    start: gesture.start, end: end, dragged: gesture.dragged, page: bounds, color: gesture.color)
            }
        case .move(let record):
            guard gesture.dragged else { return }
            gesture.preview = AnnotationGeometry.moved(record, from: gesture.start, to: end, page: bounds)
        case .resize(let record, let handle):
            guard gesture.dragged else { return }
            gesture.preview = AnnotationGeometry.resized(record, handle: handle, to: end)
        }
        if gesture.dragged, gesture.hiddenOriginal == nil, let record = gesture.operation.original,
           let native = PDFAnnotationCodec.nativeAnnotation(id: record.id, on: source), native.shouldDisplay {
            gesture.hiddenOriginal = native
            native.shouldDisplay = false
            annotationsChanged(on: source)
        }
        invalidateOverlay(on: gesture.pageID)
    }

    func finishGesture(at point: CGPoint, on page: PDFPage) {
        guard let gesture, let session else { return }
        updateGesture(at: point, on: page)
        endGesture()
        do {
            switch gesture.operation {
            case .markup(let kind):
                if gesture.dragged { applyMarkup(kind) }
            case .create(let kind):
                let record: AnnotationRecord?
                if let stroke = gesture.ink, gesture.dragged {
                    record = stroke.finish(id: gesture.id, pageID: gesture.pageID, color: gesture.color, width: 2)
                } else { record = gesture.preview }
                guard let record else { return }
                try session.apply(.addAnnotation(record))
                annotationsChanged(on: page)
                select(record)
                if kind == .stickyNote || kind == .freeText { openEditor(for: record) }
            case .move(let original), .resize(let original, _):
                guard gesture.dragged, var updated = gesture.preview, updated != original else { return }
                updated.modificationDate = Date()
                try session.apply(.updateAnnotation(before: original, after: updated))
                annotationsChanged(on: page)
            }
        } catch { report(error) }
    }

    private func endGesture() {
        guard let active = gesture else { return }
        gesture = nil
        if let native = active.hiddenOriginal {
            native.shouldDisplay = true
            if let page = native.page { annotationsChanged(on: page) }
        }
        invalidateOverlay(on: active.pageID)
    }

    func applyMarkup(_ kind: AnnotationKind) {
        guard [.highlight, .underline, .strikeOut].contains(kind), let session, let selection = currentSelection else { return }
        let groups = PDFSelectionHelper.geometry(for: selection, identities: session.identities)
        guard !groups.isEmpty else { return }
        let records: [AnnotationRecord] = groups.compactMap { group in
            guard let page = session.identities.page(for: group.pageID) else { return nil }
            let excerpts = (0..<selection.numberOfTextRanges(on: page)).compactMap {
                page.selection(for: selection.range(at: $0, on: page))?.string
            }
            return AnnotationRecord(pageID: group.pageID, kind: kind, bounds: group.bounds,
                                    color: annotationColor.color(for: kind), contents: excerpts.joined(separator: "\n"),
                                    quadPoints: group.quadPoints)
        }
        // Check every target before opening the undo group. The fresh records use append-only
        // insertion and stay on the main actor through the last add.
        guard records.count == groups.count, records.allSatisfy({ record in
            guard let page = session.identities.page(for: record.pageID) else { return false }
            return !page.annotations.contains { $0.value(forAnnotationKey: .name) as? String == record.id }
        }) else { return }
        session.undoManager.beginUndoGrouping()
        defer { session.undoManager.endUndoGrouping() }
        do {
            for record in records {
                try session.apply(.addAnnotation(record))
                if let page = session.identities.page(for: record.pageID) { annotationsChanged(on: page) }
            }
            session.undoManager.setActionName(AnnotationTool(kind: kind).title)
            clearSelection()
            select(records.first)
        } catch { report(error) }
    }

    func deleteSelectedAnnotation() {
        guard let session, let record = selectedRecord else { return }
        do {
            endGesture()
            try session.apply(.removeAnnotation(record))
            select(nil)
            if let page = session.identities.page(for: record.pageID) { annotationsChanged(on: page) }
        } catch { report(error) }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117:
            if selectedAnnotationID != nil { deleteSelectedAnnotation() }
            else { super.keyDown(with: event) }
        case 53: cancelOperation(nil)
        case 49 where tool == .select && event.modifierFlags.intersection([.command, .control, .option]).isEmpty:
            if event.modifierFlags.contains(.shift) {
                documentView?.enclosingScrollView?.pageUp(nil)
            } else {
                documentView?.enclosingScrollView?.pageDown(nil)
            }
        case 4 where tool == .select && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty:
            isPanMode.toggle()
        case 115: // Home
            goToFirstPage(nil)
        case 119: // End
            goToLastPage(nil)
        default: super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49, spacePanning {
            spacePanning = false
            window?.invalidateCursorRects(for: self)
        }
        super.keyUp(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if case .markup = gesture?.operation { clearSelection() }
        endGesture()
        closeEditor()
        select(nil)
        isPanMode = false
        tool = .select
    }

    private func report(_ error: Error) {
        if let window, window.isVisible { window.presentError(error) }
    }
}

extension InteractivePDFView {
    private func selectionMenu() -> NSMenu? {
        guard session != nil, currentSelection?.string?.isEmpty == false else { return nil }
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        _ = item("Copy", #selector(copy(_:)))
        menu.addItem(.separator())
        for tool in [AnnotationTool.highlight, .underline, .strikeOut] {
            item(tool.title, #selector(markSelection(_:))).representedObject = tool.rawValue
        }
        _ = item("Add Sticky Note", #selector(noteFromSelection))
        _ = item("Add Bookmark from Selection", #selector(bookmarkFromSelection))
        return menu
    }

    private func canvasMenu() -> NSMenu? {
        guard session != nil, let reader = window?.windowController as? ReaderWindowController else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, tag: Int = 0) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = reader
            item.tag = tag
        }
        add("Back", #selector(ReaderWindowController.goBackInHistory(_:)))
        add("Forward", #selector(ReaderWindowController.goForwardInHistory(_:)))
        menu.addItem(.separator())
        add("Zoom In", #selector(ReaderWindowController.zoomIn(_:)))
        add("Zoom Out", #selector(ReaderWindowController.zoomOut(_:)))
        add("Actual Size", #selector(ReaderWindowController.actualSize(_:)))
        add("Fit Width", #selector(ReaderWindowController.fitWidth(_:)))
        add("Fit Page", #selector(ReaderWindowController.fitPage(_:)))
        menu.addItem(.separator())
        add("Single Page", #selector(ReaderWindowController.selectMode(_:)), tag: 0)
        add("Continuous", #selector(ReaderWindowController.selectMode(_:)), tag: 1)
        add("Two-Up", #selector(ReaderWindowController.selectMode(_:)), tag: 2)
        add("Two-Up Continuous", #selector(ReaderWindowController.selectMode(_:)), tag: 3)
        add("Book Mode", #selector(ReaderWindowController.toggleBookMode(_:)))
        menu.addItem(.separator())
        add("Rotate Right", #selector(ReaderWindowController.rotatePageRight(_:)))
        add("Rotate Left", #selector(ReaderWindowController.rotatePageLeft(_:)))
        add("Add Bookmark", #selector(ReaderWindowController.addBookmarkFromView(_:)))
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? { selectionMenu() ?? canvasMenu() ?? super.menu(for: event) }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = selectionMenu() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        if let menu = canvasMenu() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    @objc private func markSelection(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String, let kind = AnnotationKind(rawValue: name) { applyMarkup(kind) }
    }

    @objc private func noteFromSelection() {
        guard let session, let selection = currentSelection,
              let group = PDFSelectionHelper.geometry(for: selection, identities: session.identities).first,
              let page = session.identities.page(for: group.pageID), let line = group.lineBounds.first else { return }
        let point = CGPoint(x: line.minX, y: line.maxY)
        guard let record = AnnotationGeometry.placement(kind: .stickyNote, id: UUID().uuidString,
            pageID: group.pageID, start: point, end: point, dragged: false, page: page.bounds(for: displayBox),
            color: annotationColor.color(for: .stickyNote)) else { return }
        do {
            try session.apply(.addAnnotation(record))
            clearSelection()
            annotationsChanged(on: page)
            select(record)
            openEditor(for: record)
        } catch { report(error) }
    }

    @objc private func bookmarkFromSelection() { onAddBookmarkFromSelection?() }

    func commitEditing() { editor?.commitContents() }

    private func openEditor(for record: AnnotationRecord) {
        guard let session, let page = session.identities.page(for: record.pageID), window?.isVisible == true else { return }
        closeEditor()
        let editor = AnnotationEditorViewController(session: session, record: record)
        let popover = NSPopover()
        self.editor = editor
        editorPopover = popover
        editor.onDelete = { [weak self] in
            self?.selectAnnotation(nil)
            self?.annotationsChanged(on: page)
        }
        editor.didCommit = { [weak self] in self?.annotationsChanged(on: page) }
        popover.delegate = self
        popover.behavior = .transient
        popover.contentViewController = editor
        let visible = convert(record.bounds, from: page).intersection(bounds)
        popover.show(relativeTo: visible.isNull ? bounds : visible, of: self, preferredEdge: .maxX)
        editor.focusContents()
    }

    private func closeEditor() {
        guard let popover = editorPopover else { return }
        commitEditing()
        editorPopover = nil
        editor = nil
        popover.close()
    }

    func popoverWillClose(_ notification: Notification) {
        guard notification.object as? NSPopover === editorPopover else { return }
        commitEditing()
        editor = nil
        editorPopover = nil
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        let overlay = AnnotationPageOverlay(canvas: self, page: page)
        overlays.setObject(overlay, forKey: page)
        return overlay
    }

    private func invalidateOverlay(on id: PageID?) {
        guard let id, let page = session?.identities.page(for: id) else { return }
        overlays.object(forKey: page)?.needsDisplay = true
    }

    fileprivate func drawOverlay(for page: PDFPage, in context: CGContext) {
        guard let id = session?.identities.id(for: page) else { return }
        let active = gesture.flatMap { $0.pageID == id ? $0 : nil }
        let frame = active?.preview ?? (selectedAnnotation?.pageID == id && tool == .select ? selectedRecord : nil)
        if let stroke = active?.ink, let active, active.dragged {
            stroke.draw(color: active.color.nsColor.withAlphaComponent(0.75), width: 2)
        }
        if let record = active?.preview {
            context.saveGState()
            context.setAlpha(0.72)
            PDFAnnotationCodec.make(record).draw(with: displayBox, in: context)
            context.restoreGState()
        }
        guard let record = frame else { return }
        let width = 1.1 / scaleFactor
        let inset = 1.5 / scaleFactor
        context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.83).cgColor)
        context.setLineWidth(width)
        context.stroke(record.bounds.insetBy(dx: -inset, dy: -inset))
        guard tool == .select else { return }
        let radius = 3.3 / scaleFactor
        context.setFillColor(NSColor.white.cgColor)
        for handle in AnnotationGeometry.handles(for: record) {
            guard let p = handle.position(in: record) else { continue }
            context.addEllipse(in: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
            context.drawPath(using: .fillStroke)
        }
    }
}

/// PDFKit sizes and reuses these overlays as pages enter and leave the viewport. Derive the
/// page transform from PDFView itself so rotated pages and nonzero crop origins follow its layout.
private final class AnnotationPageOverlay: NSView {
    private weak var canvas: InteractivePDFView?
    private weak var page: PDFPage?

    init(canvas: InteractivePDFView, page: PDFPage) {
        self.canvas = canvas
        self.page = page
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let canvas, let page, let context = NSGraphicsContext.current?.cgContext else { return }
        func mapped(_ point: CGPoint) -> CGPoint { convert(canvas.convert(point, from: page), from: canvas) }
        let origin = mapped(.zero), x = mapped(CGPoint(x: 1, y: 0)), y = mapped(CGPoint(x: 0, y: 1))
        context.saveGState()
        context.concatenate(CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y,
                                              c: y.x - origin.x, d: y.y - origin.y, tx: origin.x, ty: origin.y))
        canvas.drawOverlay(for: page, in: context)
        context.restoreGState()
    }
}
