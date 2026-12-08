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
    var onColorChange: ((AnnotationColor) -> Void)?
    var onPanModeChange: ((Bool) -> Void)?
    var onBeforeExternalJump: ((PageAnchor, PageID) -> Void)?
    var onSelectionFinished: (() -> Void)?
    var annotationColor: AnnotationColor = .yellow {
        didSet {
            guard oldValue != annotationColor else { return }
            onColorChange?(annotationColor)
        }
    }
    var strokeWidth: CGFloat = 2
    var eraserMode: EraserMode = .object
    var eraserSize: EraserSize = .medium {
        didSet {
            guard oldValue != eraserSize else { return }
            window?.invalidateCursorRects(for: self)
        }
    }
    private var hoverEraseTarget: AnnotationRecord.Reference?
    private var hoverTrackingArea: NSTrackingArea?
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
                hideQuickBar()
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
            if tool != .select { hideQuickBar() }
            endGesture()
            clearHoverEraseTarget()
            invalidateOverlay(on: selectedAnnotation?.pageID)
            window?.invalidateCursorRects(for: self)
            onToolChange?(tool)
        }
    }
    private var gesture: CanvasGesture?
    private var ownsMouseSequence = false
    private let overlays = NSMapTable<PDFPage, AnnotationPageOverlay>.weakToWeakObjects()
    private var editorPopover: NSPopover?
    private var editor: AnnotationEditorViewController?
    private let quickBar = SelectionQuickBarView(frame: .zero)
    private var selectionDebounceTask: Task<Void, Never>?
    private weak var observedClipView: NSClipView?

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
        configureQuickBar()
    }

    private func configureQuickBar() {
        addSubview(quickBar)
        quickBar.onHighlight = { [weak self] color in
            guard let self else { return }
            self.hideQuickBar()
            self.annotationColor = color
            self.applyMarkup(.highlight, color: color)
        }
        quickBar.onUnderline = { [weak self] in
            self?.hideQuickBar()
            self?.applyMarkup(.underline)
        }
        quickBar.onStrikeOut = { [weak self] in
            self?.hideQuickBar()
            self?.applyMarkup(.strikeOut)
        }
        quickBar.onStickyNote = { [weak self] in
            self?.hideQuickBar()
            self?.noteFromSelection()
        }
        quickBar.onCopy = { [weak self] in
            self?.copy(nil)
            self?.hideQuickBar()
        }
        quickBar.onBookmark = { [weak self] in
            self?.hideQuickBar()
            self?.bookmarkFromSelection()
        }
        onSelectionFinished = { [weak self] in
            self?.showQuickBarIfNeeded()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSelectionChangedNotification),
            name: .PDFViewSelectionChanged, object: self
        )
    }

    func hideQuickBar() {
        selectionDebounceTask?.cancel()
        quickBar.isHidden = true
    }

    private func showQuickBarIfNeeded() {
        selectionDebounceTask?.cancel()
        guard window?.isVisible == true, tool == .select, !isPanMode else {
            quickBar.isHidden = true
            return
        }
        if let clip = documentView?.enclosingScrollView?.contentView, clip !== observedClipView {
            if let old = observedClipView {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: old)
            }
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(repositionQuickBarOnScroll),
                name: NSView.boundsDidChangeNotification, object: clip
            )
            observedClipView = clip
        }
        quickBar.reposition(for: currentSelection, in: self)
    }

    @objc private func handleSelectionChangedNotification() {
        guard currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            hideQuickBar()
            return
        }
        // Debounce keyboard-driven selection expansion; mouseUp shows immediately via onSelectionFinished.
        selectionDebounceTask?.cancel()
        selectionDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            self?.showQuickBarIfNeeded()
        }
    }

    @objc private func repositionQuickBarOnScroll() {
        guard !quickBar.isHidden else { return }
        quickBar.reposition(for: currentSelection, in: self)
    }

    required init?(coder: NSCoder) { nil }

    func display(_ session: DocumentSession) {
        hideQuickBar()
        closeEditor()
        endGesture()
        clearHoverEraseTarget()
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
        case erase(EraserMode)

        var original: AnnotationRecord? {
            switch self {
            case .move(let record), .resize(let record, _): record
            case .create, .markup, .erase: nil
            }
        }
    }

    let operation: Operation
    let pageID: PageID
    let start: CGPoint
    let id = UUID().uuidString
    let color: RGBAColor
    let strokeWidth: CGFloat
    let ink: InkStroke?
    var dragged = false
    var preview: AnnotationRecord?
    var hiddenOriginals: [PDFAnnotation] = []
    var hiddenIDs = Set<AnnotationRecord.Reference>()
    // Eraser state: nil value means full deletion; non-nil value means split ink replacement.
    var eraseLastPoint: (pageID: PageID, point: CGPoint)?
    var eraseEdits: [AnnotationRecord.Reference: AnnotationRecord?] = [:]
    var eraseOriginals: [AnnotationRecord.Reference: AnnotationRecord] = [:]
    var erasePreviewCache: [AnnotationRecord.Reference: PDFAnnotation] = [:]
    var eraseTouchedPages = Set<PageID>()
    var eraserTrail: [(pageID: PageID, point: CGPoint)] = []

    init(_ operation: Operation, pageID: PageID, start: CGPoint, color: RGBAColor, strokeWidth: CGFloat = 2) {
        self.operation = operation
        self.pageID = pageID
        self.start = start
        self.color = color
        self.strokeWidth = strokeWidth
        if case .create(.ink) = operation { ink = InkStroke(at: start) } else { ink = nil }
        if case .erase = operation {
            eraseLastPoint = (pageID, start)
            eraseTouchedPages.insert(pageID)
            eraserTrail.append((pageID, start))
        }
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
        if case .erase = gesture?.operation { endGesture() }
        if let original = gesture?.operation.original, original != selectedRecord { endGesture() }
        if let record = selectedRecord {
            editor?.refresh(record)
            invalidateOverlay(on: record.pageID)
        } else {
            select(nil)
        }
        for page in visiblePages { annotationsChanged(on: page) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverEraseTarget()
        super.mouseExited(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if tool == .eraser {
            activeEraserCursor().set()
            if gesture == nil, eraserMode == .object {
                updateHoverEraseTarget(for: event)
            }
        } else if hoverEraseTarget != nil {
            clearHoverEraseTarget()
        }
    }

    private func activeEraserCursor() -> NSCursor {
        let radius = eraserMode == .object ? 7 : eraserSize.screenRadius
        return EraserGeometry.eraserCursor(diameter: radius * 2)
    }

    private func clearHoverEraseTarget() {
        guard let old = hoverEraseTarget else { return }
        hoverEraseTarget = nil
        invalidateOverlay(on: old.pageID)
    }

    private func updateHoverEraseTarget(for event: NSEvent) {
        guard let session else { clearHoverEraseTarget(); return }
        let location = convert(event.locationInWindow, from: nil)
        guard let page = page(for: location, nearest: false),
              let pageID = session.identities.id(for: page) else {
            clearHoverEraseTarget()
            return
        }
        let pt = convert(location, to: page)
        let r = 7 / max(scaleFactor, 0.05)
        let hit = session.annotationsByPage[pageID]?.last { record in
            PDFAnnotationCodec.nativeAnnotation(id: record.id, on: page)?.shouldDisplay == true
                && EraserGeometry.intersectsCapsule(from: pt, to: pt, radius: r, record: record, isClick: true)
        }
        let nextRef = hit?.reference
        guard nextRef != hoverEraseTarget else { return }
        let oldPage = hoverEraseTarget?.pageID
        hoverEraseTarget = nextRef
        invalidateOverlay(on: oldPage)
        invalidateOverlay(on: nextRef?.pageID)
    }

    /// PDFDocumentView forwards page mouse events to its PDFView. Unhandled events retain PDFKit's
    /// native text selection, links and widgets. PDFView.h documents the page/viewport conversions.
    override func mouseDown(with event: NSEvent) {
        // Clicks on the floating quick-action bar are handled by its buttons directly.
        if !quickBar.isHidden, quickBar.frame.contains(convert(event.locationInWindow, from: nil)) {
            super.mouseDown(with: event)
            return
        }
        hideQuickBar()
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
           beginGesture(at: convert(location, to: page), on: page, clickCount: event.clickCount,
                        optionHeld: event.modifierFlags.contains(.option),
                        stylusEraser: event.pointingDeviceType == .eraser) {
            ownsMouseSequence = true
            if editorPopover == nil { window?.makeFirstResponder(self) }
            return
        }
        select(nil)
        super.mouseDown(with: event)
    }

    @discardableResult
    func beginGesture(at point: CGPoint, on page: PDFPage, clickCount: Int = 1,
                      optionHeld: Bool = false, stylusEraser: Bool = false) -> Bool {
        guard let session, let pageID = session.identities.id(for: page) else { return false }
        closeEditor()
        if tool == .eraser || stylusEraser {
            select(nil)
            clearSelection()
            clearHoverEraseTarget()
            let effectiveMode: EraserMode = stylusEraser ? .partial : (optionHeld ? eraserMode.toggled : eraserMode)
            let clamped = point.clamped(to: page.bounds(for: displayBox))
            let g = CanvasGesture(.erase(effectiveMode), pageID: pageID, start: clamped, color: .init(red: 1, green: 0, blue: 0, alpha: 1))
            gesture = g
            applyEraseSample(from: clamped, to: clamped, on: page, pageID: pageID, mode: effectiveMode, isClick: true, gesture: g)
            invalidateOverlay(on: pageID)
            return true
        }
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
                                    color: annotationColor.color(for: kind), strokeWidth: strokeWidth)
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
        guard ownsMouseSequence else {
            super.mouseUp(with: event)
            if tool == .select, currentSelection?.string?.isEmpty == false {
                onSelectionFinished?()
            }
            return
        }
        ownsMouseSequence = false
        if gesture != nil { track(event, finishing: true) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isPanMode || spacePanning {
            addCursorRect(bounds, cursor: panOrigin == nil ? .openHand : .closedHand)
        } else if tool == .eraser {
            addCursorRect(bounds, cursor: activeEraserCursor())
        } else if [.rectangle, .ellipse, .line, .arrow, .ink].contains(tool) {
            addCursorRect(bounds, cursor: .crosshair)
        } else if [.highlight, .underline, .strikeOut].contains(tool) {
            addCursorRect(bounds, cursor: .iBeam)
        }
    }

    private func track(_ event: NSEvent, finishing: Bool) {
        guard let gesture, let startPage = session?.identities.page(for: gesture.pageID) else { endGesture(); return }
        let location = convert(event.locationInWindow, from: nil)
        let endPage: PDFPage
        switch gesture.operation {
        case .markup, .erase:
            endPage = page(for: location, nearest: true) ?? startPage
        default:
            endPage = startPage
        }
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
        case .erase(let mode):
            guard let targetPageID = session.identities.id(for: page) else { return }
            let prev = (gesture.eraseLastPoint?.pageID == targetPageID ? gesture.eraseLastPoint?.point : nil) ?? end
            gesture.eraseLastPoint = (targetPageID, end)
            gesture.eraseTouchedPages.insert(targetPageID)
            gesture.eraserTrail.append((targetPageID, end))
            if gesture.eraserTrail.count > 20 { gesture.eraserTrail.removeFirst() }
            applyEraseSample(from: prev, to: end, on: page, pageID: targetPageID,
                             mode: mode, isClick: !gesture.dragged, gesture: gesture)
            invalidateOverlay(on: targetPageID)
            return
        case .markup:
            guard gesture.dragged else { return }
            let selection = document?.selection(from: source, at: gesture.start, to: page, at: end)
            setCurrentSelection(selection, animate: false)
        case .create(let kind):
            if let stroke = gesture.ink { stroke.append(end) }
            else {
                gesture.preview = AnnotationGeometry.placement(
                    kind: kind, id: gesture.id, pageID: gesture.pageID,
                    start: gesture.start, end: end, dragged: gesture.dragged,
                    page: bounds, color: gesture.color, lineWidth: gesture.strokeWidth
                )
            }
        case .move(let record):
            guard gesture.dragged else { return }
            gesture.preview = AnnotationGeometry.moved(record, from: gesture.start, to: end, page: bounds)
        case .resize(let record, let handle):
            guard gesture.dragged else { return }
            gesture.preview = AnnotationGeometry.resized(record, handle: handle, to: end)
        }
        if gesture.dragged, gesture.hiddenOriginals.isEmpty, let record = gesture.operation.original,
           let native = PDFAnnotationCodec.nativeAnnotation(id: record.id, on: source), native.shouldDisplay {
            gesture.hiddenOriginals.append(native)
            native.shouldDisplay = false
            annotationsChanged(on: source)
        }
        invalidateOverlay(on: gesture.pageID)
    }

    private func applyEraseSample(
        from p0: CGPoint, to p1: CGPoint, on page: PDFPage, pageID: PageID,
        mode: EraserMode, isClick: Bool, gesture: CanvasGesture
    ) {
        guard let session, let records = session.annotationsByPage[pageID], !records.isEmpty else { return }
        let screenR = mode == .object ? 7.0 : eraserSize.screenRadius
        let pageR = screenR / max(scaleFactor, 0.05)

        // Click-only erases the topmost matching annotation; sweep erases every intersecting annotation.
        let candidates: [AnnotationRecord] = isClick ? records.reversed() : records
        var changedNative = false
        for baseRecord in candidates {
            let ref = baseRecord.reference
            if let existing = gesture.eraseEdits[ref] {
                // Already scheduled for full deletion.
                guard let currentPartial = existing else { continue }
                // Further split an already-partially-erased Ink stroke during the same swipe.
                if mode == .partial && currentPartial.kind == .ink {
                    let next = EraserGeometry.splitInk(currentPartial, along: p0, to: p1, radius: pageR)
                    if next != currentPartial {
                        gesture.eraseEdits[ref] = next
                        if let next {
                            gesture.erasePreviewCache[ref] = PDFAnnotationCodec.make(next)
                        } else {
                            gesture.erasePreviewCache[ref] = PDFAnnotationCodec.make(baseRecord)
                        }
                    }
                }
                continue
            }

            let native = PDFAnnotationCodec.nativeAnnotation(id: baseRecord.id, on: page)
            guard native?.shouldDisplay == true else { continue }
            guard EraserGeometry.intersectsCapsule(from: p0, to: p1, radius: pageR, record: baseRecord, isClick: isClick) else {
                continue
            }

            let replacement: AnnotationRecord?
            if mode == .partial && baseRecord.kind == .ink {
                let split = EraserGeometry.splitInk(baseRecord, along: p0, to: p1, radius: pageR)
                if split == baseRecord { continue }
                replacement = split
            } else {
                replacement = nil
            }

            gesture.eraseOriginals[ref] = baseRecord
            gesture.eraseEdits[ref] = replacement
            gesture.erasePreviewCache[ref] = PDFAnnotationCodec.make(replacement ?? baseRecord)
            if let native, gesture.hiddenIDs.insert(ref).inserted {
                native.shouldDisplay = false
                gesture.hiddenOriginals.append(native)
                changedNative = true
            }
            if isClick { break }
        }
        if changedNative { annotationsChanged(on: page) }
    }

    func finishGesture(at point: CGPoint, on page: PDFPage) {
        guard let gesture, let session else { return }
        updateGesture(at: point, on: page)
        let pendingEdits = gesture.eraseEdits
        let pendingOriginals = gesture.eraseOriginals
        let touchedPages = gesture.eraseTouchedPages
        endGesture()
        do {
            switch gesture.operation {
            case .erase:
                guard !pendingEdits.isEmpty else { return }
                // Validate every target still exists before opening the single undo group.
                let orderedRefs = session.identities.pageIDs.flatMap { pid -> [AnnotationRecord.Reference] in
                    let recs = session.annotationsByPage[pid] ?? []
                    return recs.map(\.reference).filter { pendingEdits.keys.contains($0) }
                }
                guard !orderedRefs.isEmpty else { return }
                session.undoManager.beginUndoGrouping()
                defer {
                    session.undoManager.setActionName("Erase")
                    session.undoManager.endUndoGrouping()
                }
                for ref in orderedRefs {
                    guard let original = pendingOriginals[ref],
                          let current = session.annotationsByPage[ref.pageID]?.first(where: { $0.id == ref.id }),
                          current == original,
                          let replacement = pendingEdits[ref] else { continue }
                    if let updated = replacement {
                        try session.apply(.updateAnnotation(before: original, after: updated))
                    } else {
                        try session.apply(.removeAnnotation(original))
                    }
                }
                for pid in touchedPages {
                    if let p = session.identities.page(for: pid) { annotationsChanged(on: p) }
                }
            case .markup(let kind):
                if gesture.dragged { applyMarkup(kind) }
            case .create(let kind):
                let record: AnnotationRecord?
                if let stroke = gesture.ink, gesture.dragged {
                    record = stroke.finish(id: gesture.id, pageID: gesture.pageID, color: gesture.color, width: gesture.strokeWidth)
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
        var dirtyPages: [PDFPage] = []
        for native in active.hiddenOriginals {
            native.shouldDisplay = true
            if let page = native.page, !dirtyPages.contains(where: { $0 === page }) {
                dirtyPages.append(page)
            }
        }
        for page in dirtyPages { annotationsChanged(on: page) }
        invalidateOverlay(on: active.pageID)
        for pid in active.eraseTouchedPages { invalidateOverlay(on: pid) }
    }

    func applyMarkup(_ kind: AnnotationKind, color overrideColor: AnnotationColor? = nil) {
        guard [.highlight, .underline, .strikeOut].contains(kind), let session, let selection = currentSelection else { return }
        let groups = PDFSelectionHelper.geometry(for: selection, identities: session.identities)
        guard !groups.isEmpty else { return }
        let chosenColor = (overrideColor ?? annotationColor).color(for: kind)
        let records: [AnnotationRecord] = groups.compactMap { group in
            guard session.identities.page(for: group.pageID) != nil else { return nil }
            let adjustedQuads: [[CGPoint]]
            if kind == .underline {
                // Slightly raise the bottom edge of each line quad so CJK underlines hug
                // characters cleanly instead of colliding with the top of the next line.
                adjustedQuads = group.quadPoints.map { quad in
                    guard quad.count == 4 else { return quad }
                    let topY = max(quad[0].y, quad[1].y)
                    let botY = min(quad[2].y, quad[3].y)
                    let lift = max(0, (topY - botY) * 0.08)
                    return [
                        quad[0], quad[1],
                        CGPoint(x: quad[2].x, y: quad[2].y + lift),
                        CGPoint(x: quad[3].x, y: quad[3].y + lift)
                    ]
                }
            } else {
                adjustedQuads = group.quadPoints
            }
            // Leave `contents` empty so PDFKit never draws an intrusive yellow note icon over text.
            // Excerpts are resolved dynamically via MarkupExcerpt in the sidebar & inspector.
            return AnnotationRecord(pageID: group.pageID, kind: kind, bounds: group.bounds,
                                    color: chosenColor, contents: "",
                                    quadPoints: adjustedQuads)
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
        case 14 where event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty:
            // Single-key 'E' toggles Eraser when canvas has focus.
            tool = tool == .eraser ? .select : .eraser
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
        hideQuickBar()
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
        // Draw active Eraser previews (ghost deletions + live split ink + subtle swipe trail).
        if let active = gesture, case .erase = active.operation, active.eraseTouchedPages.contains(id) {
            for (ref, replacement) in active.eraseEdits where ref.pageID == id {
                guard let cached = active.erasePreviewCache[ref] else { continue }
                context.saveGState()
                if replacement == nil {
                    context.setAlpha(0.18)
                    cached.draw(with: displayBox, in: context)
                    context.setAlpha(0.85)
                    context.setStrokeColor(NSColor.systemRed.cgColor)
                    context.setLineWidth(1.2 / max(scaleFactor, 0.05))
                    context.setLineDash(phase: 0, lengths: [4 / max(scaleFactor, 0.05), 3 / max(scaleFactor, 0.05)])
                    let b = active.eraseOriginals[ref]?.bounds ?? cached.bounds
                    context.stroke(b.insetBy(dx: -1.5 / max(scaleFactor, 0.05), dy: -1.5 / max(scaleFactor, 0.05)))
                } else {
                    context.setAlpha(0.75)
                    cached.draw(with: displayBox, in: context)
                }
                context.restoreGState()
            }
            let pageTrail = active.eraserTrail.filter { $0.pageID == id }.map(\.point)
            if pageTrail.count >= 2 {
                context.saveGState()
                context.setStrokeColor(NSColor.systemGray.withAlphaComponent(0.32).cgColor)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.setLineWidth(6 / max(scaleFactor, 0.05))
                context.beginPath()
                context.move(to: pageTrail[0])
                for p in pageTrail.dropFirst() { context.addLine(to: p) }
                context.strokePath()
                context.restoreGState()
            }
            return
        }
        // Draw red hover highlight when aiming Object Eraser at an annotation.
        if tool == .eraser, gesture == nil, let hoverRef = hoverEraseTarget, hoverRef.pageID == id,
           let record = session?.annotationsByPage[id]?.first(where: { $0.id == hoverRef.id }) {
            context.saveGState()
            let w = 1.4 / max(scaleFactor, 0.05)
            let inset = 2 / max(scaleFactor, 0.05)
            context.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.82).cgColor)
            context.setLineWidth(w)
            context.setLineDash(phase: 0, lengths: [4 / max(scaleFactor, 0.05), 3 / max(scaleFactor, 0.05)])
            context.stroke(record.bounds.insetBy(dx: -inset, dy: -inset))
            context.restoreGState()
            return
        }
        let active = gesture.flatMap { $0.pageID == id ? $0 : nil }
        let frame = active?.preview ?? (selectedAnnotation?.pageID == id && tool == .select ? selectedRecord : nil)
        if let stroke = active?.ink, let active, active.dragged {
            stroke.draw(color: active.color.nsColor.withAlphaComponent(0.75), width: active.strokeWidth)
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
