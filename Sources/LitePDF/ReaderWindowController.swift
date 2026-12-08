import AppKit
import DocumentStore
import Observation
import PDFKit
import ReaderCore
import UniformTypeIdentifiers

private final class ReaderWindow: NSWindow, NSDraggingDestination {
    var openFile: ((URL) -> Void)?

    private func files(from sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true,
                                                             .urlReadingContentsConformToTypes: [UTType.pdf.identifier]]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { files(from: sender).isEmpty ? [] : .copy }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = files(from: sender)
        for file in files { openFile?(file) }
        return !files.isEmpty
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if (modifiers == .command || modifiers == [.command, .shift]),
           ["=", "+"].contains(event.charactersIgnoringModifiers ?? ""), let reader = windowController as? ReaderWindowController,
           reader.session != nil {
            reader.zoomIn(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class ReaderWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private(set) var session: DocumentSession?
    var onOpen: ((URL) -> Void)?
    var onClose: (() -> Void)?
    let pdf = InteractivePDFView(frame: .zero)
    let sidebar = SidebarContainerViewController()
    let pageGrid = PageGridViewController()
    let history = ReadingHistory()
    private let split = NSSplitViewController()
    private var sidebarItem: NSSplitViewItem!
    private var collapseObservation: NSKeyValueObservation?
    private let emptyView = NSView()
    private let recentStack = NSStackView()
    private let dimensions = NSTextField(labelWithString: "")
    private let zoomButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let saveStatus = NSTextField(labelWithString: "")
    let pageField = NSTextField(string: "")
    let pageTotal = NSTextField(labelWithString: "/ 0")
    let layoutPicker = NSSegmentedControl()
    let historyPicker = NSSegmentedControl()
    var saveItem: NSToolbarItem?
    weak var pageGridItem: NSToolbarItem?
    weak var markupToggleItem: NSToolbarItem?
    weak var panToolItem: NSToolbarItem?
    weak var annotationToolItem: NSMenuToolbarItem?
    weak var annotationColorItem: NSMenuToolbarItem?
    weak var readingThemeItem: NSMenuToolbarItem?
    let markupBar = MarkupToolbarViewController()
    private(set) var isMarkupBarVisible = false
    private(set) var isShowingPageGrid = false
    private var sidebarCollapsedBeforeGrid: Bool?
    private let snapshots = ReaderSnapshotRefresh()
    private var displayedContent: DocumentRevision?
    private var displayedLayout: DocumentRevision?
    private var saveTask: Task<Bool, Never>?
    private var closePromptPending = false
    private var restoringPosition = false
    private(set) var conversionSheet: ConversionSheetController?
    private var infoSheet: DocumentInfoWindowController?

    init() {
        let window = ReaderWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 775),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.title = "LitePDF"
        window.minSize = NSSize(width: 650, height: 360)
        window.toolbarStyle = .unified
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "dev.litepdf.reader"
        window.delegate = self
        window.openFile = { [weak self] in self?.onOpen?($0) }
        window.registerForDraggedTypes([.fileURL])
        makeContent()
        configureToolbar()
        configureMarkupBar()
        if !window.setFrameUsingName("LitePDF Reader") { window.center() }
        window.setFrameAutosaveName("LitePDF Reader")
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdf)
        NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: pdf)
        refreshPage()
    }

    required init?(coder: NSCoder) { nil }

    private func makeContent() {
        let canvas = NSViewController()
        canvas.view = NSView()
        let status = NSView()
        let separator = NSBox()
        separator.boxType = .separator
        for field in [dimensions, saveStatus] {
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            field.textColor = .secondaryLabelColor
        }
        configureZoomButton()
        let statusStack = NSStackView(views: [dimensions, NSView(), zoomButton, saveStatus])
        statusStack.spacing = 14
        statusStack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        status.fill(with: statusStack)
        canvas.addChild(pageGrid)
        pageGrid.view.isHidden = true
        for item in [pdf, pageGrid.view, emptyView, status, separator] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            canvas.view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            pdf.leadingAnchor.constraint(equalTo: canvas.view.leadingAnchor), pdf.trailingAnchor.constraint(equalTo: canvas.view.trailingAnchor),
            pdf.topAnchor.constraint(equalTo: canvas.view.topAnchor), pdf.bottomAnchor.constraint(equalTo: separator.topAnchor),
            pageGrid.view.leadingAnchor.constraint(equalTo: pdf.leadingAnchor), pageGrid.view.trailingAnchor.constraint(equalTo: pdf.trailingAnchor),
            pageGrid.view.topAnchor.constraint(equalTo: pdf.topAnchor), pageGrid.view.bottomAnchor.constraint(equalTo: pdf.bottomAnchor),
            emptyView.leadingAnchor.constraint(equalTo: pdf.leadingAnchor), emptyView.trailingAnchor.constraint(equalTo: pdf.trailingAnchor),
            emptyView.topAnchor.constraint(equalTo: pdf.topAnchor), emptyView.bottomAnchor.constraint(equalTo: pdf.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: canvas.view.leadingAnchor), separator.trailingAnchor.constraint(equalTo: canvas.view.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1), separator.bottomAnchor.constraint(equalTo: status.topAnchor),
            status.leadingAnchor.constraint(equalTo: canvas.view.leadingAnchor), status.trailingAnchor.constraint(equalTo: canvas.view.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: canvas.view.bottomAnchor), status.heightAnchor.constraint(equalToConstant: 25)
        ])
        let open = NSButton(title: "Open PDF…", target: NSApp.delegate, action: #selector(AppDelegate.openPanel(_:)))
        open.bezelStyle = .rounded
        let drop = NSTextField(labelWithString: "or drop a PDF here")
        drop.textColor = .secondaryLabelColor
        recentStack.orientation = .vertical
        recentStack.alignment = .centerX
        recentStack.spacing = 4
        let actions = NSStackView(views: [open, drop, recentStack])
        actions.orientation = .vertical
        actions.alignment = .centerX
        actions.spacing = 10
        actions.translatesAutoresizingMaskIntoConstraints = false
        emptyView.addSubview(actions)
        NSLayoutConstraint.activate([actions.centerXAnchor.constraint(equalTo: emptyView.centerXAnchor),
                                     actions.centerYAnchor.constraint(equalTo: emptyView.centerYAnchor)])
        refreshRecentWelcomeList()
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 400
        sidebarItem.preferredThicknessFraction = 0.22
        sidebarItem.canCollapse = true
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(NSSplitViewItem(viewController: canvas))
        window?.contentViewController = split
        split.splitView.setPosition(240, ofDividerAt: 0)
        sidebarItem.isCollapsed = true
        sidebar.setExpanded(false)
        collapseObservation = sidebarItem.observe(\.isCollapsed) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.sidebar.setExpanded(!self.sidebarItem.isCollapsed)
            }
        }
        sidebar.thumbnails.onPage = { [weak self] row in self?.go(to: row) }
        sidebar.thumbnails.onWorkerChanged = { [weak self] in
            guard let self, self.isShowingPageGrid else { return }
            self.pageGrid.reload()
        }
        sidebar.thumbnails.onPagesRefreshed = { [weak self] ids in
            guard let self, self.isShowingPageGrid else { return }
            self.pageGrid.refreshPages(ids)
        }
        pageGrid.onOpenPage = { [weak self] index in
            guard let self else { return }
            self.setPageGridVisible(false)
            self.jumpWithHistory(to: index)
        }
        pageGrid.onCloseGrid = { [weak self] in self?.setPageGridVisible(false) }
        pageGrid.onBatchAction = { [weak self] action, ids in
            self?.performGridBatchAction(action, ids: ids)
        }
        sidebar.bookmarks.onAnchor = { [weak self] anchor in
            guard let self, let session, let page = session.identities.page(for: anchor.pageID) else { return }
            self.setPageGridVisible(false)
            if let origin = self.pdf.bookmarkLocation(in: session)?.anchor {
                self.history.recordJump(from: origin, to: anchor.pageID)
            }
            self.pdf.reveal(anchor, on: page)
            self.refreshAnnotationToolbar()
        }
        sidebar.bookmarks.currentBookmark = { [weak self] in
            guard let self, let session else { return nil }
            return pdf.bookmarkLocation(in: session)
        }
        sidebar.annotations.connect(to: pdf)
        pdf.onAddBookmarkFromSelection = { [weak self] in self?.addBookmarkFromView(nil) }
        pdf.onToolChange = { [weak self] tool in
            guard let self else { return }
            if tool != .select && !self.isMarkupBarVisible && self.session != nil && !self.isShowingPageGrid {
                self.setMarkupBarVisible(true)
            }
            self.refreshAnnotationToolbar()
        }
        pdf.onColorChange = { [weak self] _ in self?.refreshAnnotationToolbar() }
        pdf.onPanModeChange = { [weak self] _ in self?.refreshAnnotationToolbar() }
        pdf.onBeforeExternalJump = { [weak self] origin, destination in
            self?.history.recordJump(from: origin, to: destination)
            self?.refreshAnnotationToolbar()
        }
        sidebar.search.onHitWithContext = { [weak self] hit, samePage in
            guard let self, let session, let page = session.identities.page(for: hit.pageID) else { return }
            self.setPageGridVisible(false)
            if let origin = self.pdf.bookmarkLocation(in: session)?.anchor {
                self.history.recordJump(from: origin, to: hit.pageID)
            }
            self.pdf.reveal(hit, allHitsOnPage: samePage, on: page)
            self.refreshAnnotationToolbar()
        }
        sidebar.search.onClear = { [weak self] in self?.pdf.clearSearchHighlight() }
    }

    private func configureZoomButton() {
        zoomButton.isBordered = false
        zoomButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        zoomButton.contentTintColor = .secondaryLabelColor
        zoomButton.setAccessibilityLabel("Zoom level")
        let menu = NSMenu(title: "Zoom")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        for percent in [50, 75, 100, 125, 150, 200, 300] {
            let item = menu.addItem(withTitle: "\(percent)%", action: #selector(selectZoomPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = percent
        }
        menu.addItem(.separator())
        let actual = menu.addItem(withTitle: "Actual Size", action: #selector(actualSize(_:)), keyEquivalent: "")
        actual.target = self
        let fitW = menu.addItem(withTitle: "Fit Width", action: #selector(fitWidth(_:)), keyEquivalent: "")
        fitW.target = self
        let fitP = menu.addItem(withTitle: "Fit Page", action: #selector(fitPage(_:)), keyEquivalent: "")
        fitP.target = self
        zoomButton.menu = menu
        zoomButton.isHidden = true
    }

    func refreshRecentWelcomeList() {
        for sub in recentStack.arrangedSubviews {
            recentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        let recents = Array(ReadingPreferencesStore.shared.recentURLs().prefix(5))
        guard !recents.isEmpty else { return }
        let header = NSTextField(labelWithString: "Recent Documents")
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = .tertiaryLabelColor
        recentStack.addArrangedSubview(header)
        for url in recents {
            let button = NSButton(title: url.lastPathComponent, target: self, action: #selector(openRecentFromWelcome(_:)))
            button.isBordered = false
            button.font = .systemFont(ofSize: 12)
            button.contentTintColor = .controlAccentColor
            button.toolTip = url.path
            button.identifier = NSUserInterfaceItemIdentifier(url.path)
            recentStack.addArrangedSubview(button)
        }
    }

    @objc private func openRecentFromWelcome(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        onOpen?(URL(fileURLWithPath: path))
    }

    func display(_ session: DocumentSession) {
        if let previous = self.session { saveReadingState(for: previous) }
        snapshots.cancel()
        commitPendingEdits()
        self.session = session
        history.reset()
        setPageGridVisible(false)
        displayedContent = nil
        displayedLayout = nil
        pdf.display(session)
        pageGrid.configure(session: session, thumbnails: sidebar.thumbnails)
        emptyView.isHidden = true
        sidebarItem.isCollapsed = false
        sidebar.setExpanded(true)
        restoreReadingState(for: session)
        ReadingPreferencesStore.shared.recordRecent(session.url)
        window?.makeFirstResponder(pdf)
        observeSession(session)
    }

    private func restoreReadingState(for session: DocumentSession) {
        restoringPosition = true
        defer { restoringPosition = false }
        if let saved = ReadingPreferencesStore.shared.readingState(for: session.url) {
            let modes: [PDFDisplayMode] = [.singlePage, .singlePageContinuous, .twoUp, .twoUpContinuous]
            if let mode = PDFDisplayMode(rawValue: saved.displayModeRaw), let idx = modes.firstIndex(of: mode) {
                layoutPicker.selectedSegment = idx
                pdf.setMode(mode)
            }
            pdf.setBookMode(saved.displaysAsBook)
            if let theme = ReadingTheme(rawValue: saved.readingThemeRaw) {
                pdf.readingTheme = theme
                applyWindowAppearance(for: theme)
            }
            let targetIndex = max(0, min(saved.pageIndex, session.document.pageCount - 1))
            if let page = session.document.page(at: targetIndex) {
                pdf.go(to: page)
            }
            switch saved.fitMode {
            case "page": pdf.fit(.page)
            case "custom" where saved.scaleFactor.isFinite && saved.scaleFactor > 0:
                pdf.setZoomLevel(CGFloat(saved.scaleFactor))
            default: pdf.fit(.width)
            }
        } else {
            pdf.fit(.width)
        }
    }

    private func saveReadingState(for session: DocumentSession) {
        guard !restoringPosition,
              let current = pdf.currentPage,
              let id = session.identities.id(for: current),
              let pageIndex = session.identities.index(of: id) else { return }
        let fitString: String
        switch pdf.activeFitMode {
        case .width: fitString = "width"
        case .page: fitString = "page"
        case nil: fitString = "custom"
        }
        let state = SavedReadingState(
            pageIndex: pageIndex,
            displayModeRaw: pdf.displayMode.rawValue,
            displaysAsBook: pdf.displaysAsBook,
            fitMode: fitString,
            scaleFactor: Double(pdf.scaleFactor),
            readingThemeRaw: pdf.readingTheme.rawValue,
            updatedAt: Date().timeIntervalSince1970
        )
        ReadingPreferencesStore.shared.saveReadingState(state, for: session.url)
    }

    private func observeSession(_ session: DocumentSession) {
        guard self.session === session else { return }
        withObservationTracking {
            updateDocument(session)
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                if let session { self?.observeSession(session) }
            }
        }
    }

    private func updateDocument(_ session: DocumentSession) {
        window?.representedURL = session.url
        window?.title = session.url.lastPathComponent
        window?.isDocumentEdited = session.isDirty
        saveStatus.stringValue = session.isSaving ? "Saving…" : (session.isDirty ? "Edited" : "Saved")
        saveItem?.image = NSImage(systemSymbolName: session.isDirty ? "square.and.arrow.down.fill" : "square.and.arrow.down",
                                  accessibilityDescription: saveStatus.stringValue)
        saveItem?.toolTip = session.isDirty ? "Save changes" : "Save document"
        sidebar.bookmarks.display(session)
        snapshots.update(session, sidebar: sidebar)
        if displayedContent != session.pageContentRevision {
            displayedContent = session.pageContentRevision
            sidebar.annotations.display(session)
            pdf.refreshAnnotations()
        }
        if displayedLayout != session.pageLayoutRevision {
            displayedLayout = session.pageLayoutRevision
            history.prune(validPageIDs: Set(session.identities.pageIDs))
            pdf.layoutDocumentView()
            if isShowingPageGrid { pageGrid.reload() }
            refreshPage()
        }
        refreshAnnotationToolbar()
        window?.toolbar?.validateVisibleItems()
    }

    @objc private func pageChanged() {
        pdf.applyFit()
        refreshPage()
    }

    @objc private func scaleChanged() {
        zoomButton.isHidden = session == nil
        let label = session == nil ? "" : "\(Int((pdf.scaleFactor * 100).rounded()))%"
        zoomButton.item(at: 0)?.title = label
        zoomButton.title = label
    }

    private func refreshPage() {
        let total = session?.document.pageCount ?? 0
        let index = pdf.currentPage.flatMap { session?.identities.id(for: $0) }.flatMap { session?.identities.index(of: $0) }
        if pageField.currentEditor() == nil { pageField.stringValue = index.map { String($0 + 1) } ?? "" }
        pageTotal.stringValue = "/ \(total)"
        pageField.isEnabled = total > 0
        layoutPicker.isEnabled = total > 0
        if let index, let page = pdf.currentPage {
            let size = InteractivePDFView.displaySize(of: page)
            dimensions.stringValue = String(format: "%.0f × %.0f pt", size.width, size.height)
            sidebar.thumbnails.select(row: index)
        } else { dimensions.stringValue = "" }
        scaleChanged()
        window?.toolbar?.validateVisibleItems()
    }

    private func go(to index: Int) {
        guard let session, (0..<session.document.pageCount).contains(index), let page = session.document.page(at: index) else { return }
        pdf.go(to: page)
    }

    func jumpWithHistory(to index: Int) {
        guard let session, (0..<session.document.pageCount).contains(index),
              let destID = session.identities.id(at: index) else { return }
        if let origin = pdf.bookmarkLocation(in: session)?.anchor {
            history.recordJump(from: origin, to: destID)
        }
        go(to: index)
        refreshAnnotationToolbar()
    }

    @objc func jumpToPage(_ sender: Any?) {
        guard let session else { return }
        let value = pageField.stringValue.trimmingCharacters(in: .whitespaces)
        guard let number = Int(value), number > 0, number <= session.document.pageCount else {
            NSSound.beep()
            pageField.selectText(nil)
            return
        }
        setPageGridVisible(false)
        window?.makeFirstResponder(pdf)
        jumpWithHistory(to: number - 1)
        refreshPage()
    }

    @objc func previousPage(_ sender: Any?) { pdf.goToPreviousPage(sender) }
    @objc func nextPage(_ sender: Any?) { pdf.goToNextPage(sender) }
    @objc func firstPage(_ sender: Any?) { jumpWithHistory(to: 0) }
    @objc func lastPage(_ sender: Any?) {
        guard let count = session?.document.pageCount, count > 0 else { return }
        jumpWithHistory(to: count - 1)
    }

    @objc func historySegmentClicked(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { goBackInHistory(sender) }
        else { goForwardInHistory(sender) }
    }

    @objc func goBackInHistory(_ sender: Any?) {
        guard let session, let target = history.goBack(from: pdf.bookmarkLocation(in: session)?.anchor),
              let page = session.identities.page(for: target.pageID) else { return }
        setPageGridVisible(false)
        pdf.reveal(target, on: page)
        refreshAnnotationToolbar()
    }

    @objc func goForwardInHistory(_ sender: Any?) {
        guard let session, let target = history.goForward(from: pdf.bookmarkLocation(in: session)?.anchor),
              let page = session.identities.page(for: target.pageID) else { return }
        setPageGridVisible(false)
        pdf.reveal(target, on: page)
        refreshAnnotationToolbar()
    }

    @objc func selectZoomPreset(_ sender: NSMenuItem) {
        guard sender.tag > 0 else { return }
        pdf.setZoomLevel(CGFloat(sender.tag) / 100.0)
        scaleChanged()
    }

    @objc func toggleBookMode(_ sender: Any?) {
        pdf.setBookMode(!pdf.displaysAsBook)
        window?.toolbar?.validateVisibleItems()
    }

    @objc func selectReadingTheme(_ sender: NSMenuItem) {
        guard let theme = ReadingTheme(rawValue: sender.tag) else { return }
        pdf.readingTheme = theme
        applyWindowAppearance(for: theme)
        refreshAnnotationToolbar()
    }

    private func applyWindowAppearance(for theme: ReadingTheme) {
        switch theme {
        case .darkInvert:
            window?.appearance = NSAppearance(named: .darkAqua)
        case .light, .sepia:
            window?.appearance = nil
        }
    }

    @objc func togglePanMode(_ sender: Any?) {
        guard session != nil else { return }
        setPageGridVisible(false)
        if !pdf.isPanMode { pdf.tool = .select }
        pdf.isPanMode.toggle()
        refreshAnnotationToolbar()
    }

    private func configureMarkupBar() {
        markupBar.isHidden = true
        window?.addTitlebarAccessoryViewController(markupBar)
        markupBar.onSelectTool = { [weak self] tool in
            guard let self, self.session != nil else { return }
            self.setPageGridVisible(false)
            if tool == .select {
                self.pdf.cancelOperation(nil)
            } else {
                self.pdf.isPanMode = false
                self.pdf.tool = tool
                if let kind = tool.kind, AnnotationFilter.markups.includes(kind) {
                    self.pdf.applyMarkup(kind)
                }
            }
            self.window?.makeFirstResponder(self.pdf)
            self.refreshAnnotationToolbar()
        }
        markupBar.onTogglePan = { [weak self] in self?.togglePanMode(nil) }
        markupBar.onSelectColor = { [weak self] color in
            guard let self else { return }
            self.pdf.annotationColor = color
            self.refreshAnnotationToolbar()
        }
        markupBar.onSelectStrokeWidth = { [weak self] width in
            self?.pdf.strokeWidth = width
            self?.syncMarkupBar()
        }
        markupBar.onSelectEraserMode = { [weak self] mode in
            self?.pdf.eraserMode = mode
            self?.syncMarkupBar()
        }
        markupBar.onSelectEraserSize = { [weak self] size in
            self?.pdf.eraserSize = size
            self?.syncMarkupBar()
        }
        markupBar.onDone = { [weak self] in
            self?.pdf.cancelOperation(nil)
            self?.setMarkupBarVisible(false)
        }
        syncMarkupBar()
    }

    @objc func toggleMarkupBar(_ sender: Any?) {
        guard session != nil else { return }
        if !isMarkupBarVisible { setPageGridVisible(false) }
        setMarkupBarVisible(!isMarkupBarVisible)
    }

    func setMarkupBarVisible(_ visible: Bool) {
        guard isMarkupBarVisible != visible else { return }
        isMarkupBarVisible = visible
        markupBar.isHidden = !visible
        if visible { syncMarkupBar() }
        refreshAnnotationToolbar()
        window?.toolbar?.validateVisibleItems()
    }

    func syncMarkupBar() {
        markupBar.sync(
            tool: pdf.tool, isPanMode: pdf.isPanMode, color: pdf.annotationColor,
            strokeWidth: pdf.strokeWidth, eraserMode: pdf.eraserMode, eraserSize: pdf.eraserSize
        )
    }

    @objc func togglePageGrid(_ sender: Any?) {
        guard session != nil else { return }
        setPageGridVisible(!isShowingPageGrid)
    }

    func setPageGridVisible(_ visible: Bool) {
        guard isShowingPageGrid != visible else { return }
        isShowingPageGrid = visible
        pageGrid.view.isHidden = !visible
        pdf.isHidden = visible
        if visible {
            setMarkupBarVisible(false)
            if sidebar.selectedTab == .thumbnails && !sidebarItem.isCollapsed {
                sidebarCollapsedBeforeGrid = false
                sidebarItem.isCollapsed = true
                sidebar.setExpanded(false)
            } else {
                sidebarCollapsedBeforeGrid = nil
            }
            let currentIdx = currentPageID.flatMap { session?.identities.index(of: $0) }
            pageGrid.configure(session: session, thumbnails: sidebar.thumbnails)
            pageGrid.reload(selecting: currentIdx)
        } else {
            pageGrid.stopPrefetch()
            if sidebarCollapsedBeforeGrid == false {
                sidebarItem.isCollapsed = false
                sidebar.setExpanded(true)
            }
            sidebarCollapsedBeforeGrid = nil
            window?.makeFirstResponder(pdf)
        }
        refreshAnnotationToolbar()
        window?.toolbar?.validateVisibleItems()
    }

    @objc func showDocumentInfo(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, let session else { return }
        let controller = DocumentInfoWindowController(session: session, currentPage: pdf.currentPage)
        guard let sheet = controller.window else { return }
        infoSheet = controller
        window.beginSheet(sheet) { [weak self] _ in self?.infoSheet = nil }
    }
    @objc func zoomIn(_ sender: Any?) { pdf.changeZoom(1) }
    @objc func zoomOut(_ sender: Any?) { pdf.changeZoom(-1) }
    @objc func actualSize(_ sender: Any?) { pdf.changeZoom(0) }
    @objc func fitWidth(_ sender: Any?) { pdf.fit(.width) }
    @objc func fitPage(_ sender: Any?) { pdf.fit(.page) }
    @objc func focusPageField(_ sender: Any?) {
        guard let window, let session else { return }
        if pageField.window != nil, !pageField.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(pageField)
            pageField.selectText(nil)
            return
        }
        // The native toolbar can hide items in its overflow menu at narrow widths.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 170, height: 24))
        field.placeholderString = "1–\(session.document.pageCount)"
        field.setAccessibilityLabel("Page number")
        let alert = NSAlert()
        alert.messageText = "Go to Page"
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let value = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard let page = Int(value), page > 0, page <= session.document.pageCount else { NSSound.beep(); return }
            self?.go(to: page - 1)
        }
    }

    @objc func selectMode(_ sender: Any?) {
        let index = (sender as? NSMenuItem)?.tag ?? layoutPicker.selectedSegment
        let modes: [PDFDisplayMode] = [.singlePage, .singlePageContinuous, .twoUp, .twoUpContinuous]
        guard modes.indices.contains(index) else { return }
        setPageGridVisible(false)
        layoutPicker.selectedSegment = index
        pdf.setMode(modes[index])
    }

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarItem.isCollapsed.toggle()
        sidebar.setExpanded(!sidebarItem.isCollapsed)
    }

    @objc func switchSidebar(_ sender: NSMenuItem) {
        if let tab = SidebarTab(rawValue: sender.tag) { show(tab) }
    }

    private func show(_ tab: SidebarTab) {
        sidebarItem.isCollapsed = false
        sidebar.select(tab)
        sidebar.setExpanded(true)
    }

    @objc func addBookmarkFromView(_ sender: Any?) {
        guard session != nil else { return }
        show(.bookmarks)
        sidebar.bookmarks.addBookmark(sender)
    }

    @objc func addBookmarkFolder(_ sender: Any?) {
        guard session != nil else { return }
        show(.bookmarks)
        sidebar.bookmarks.addFolder(sender)
    }

    @objc func indentSelectedBookmark(_ sender: Any?) {
        show(.bookmarks)
        sidebar.bookmarks.indentBookmark(sender)
    }

    @objc func outdentSelectedBookmark(_ sender: Any?) {
        show(.bookmarks)
        sidebar.bookmarks.outdentBookmark(sender)
    }

    @objc func chooseAnnotationTool(_ sender: NSMenuItem) {
        let tools = AnnotationTool.allCases
        guard session != nil, tools.indices.contains(sender.tag) else { return }
        let tool = tools[sender.tag]
        if tool == .select {
            pdf.cancelOperation(sender)
        } else {
            pdf.tool = tool
            if let kind = tool.kind, AnnotationFilter.markups.includes(kind) { pdf.applyMarkup(kind) }
        }
        window?.makeFirstResponder(pdf)
    }

    @objc func markupSelection(_ sender: NSMenuItem) {
        let tools = AnnotationTool.allCases
        guard tools.indices.contains(sender.tag), let kind = tools[sender.tag].kind else { return }
        pdf.applyMarkup(kind)
    }

    @objc func chooseAnnotationColor(_ sender: NSMenuItem) {
        let colors = AnnotationColor.allCases
        guard session != nil, colors.indices.contains(sender.tag) else { return }
        pdf.annotationColor = colors[sender.tag]
        refreshAnnotationToolbar()
    }

    @objc func findInDocument(_ sender: Any?) { show(.search); sidebar.search.focusField() }
    @objc func findNext(_ sender: Any?) { show(.search); sidebar.search.navigate(by: 1) }
    @objc func findPrevious(_ sender: Any?) { show(.search); sidebar.search.navigate(by: -1) }

    @objc func exportDocument(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, let session, session.document.pageCount > 0,
              commitPendingEdits() else { return }
        let index = currentPageID.flatMap(session.identities.index(of:)) ?? 0
        let controller = ConversionSheetController(session: session, currentPageIndex: index)
        guard let sheet = controller.window else { return }
        conversionSheet = controller
        window.beginSheet(sheet) { [weak self] _ in self?.conversionSheet = nil }
    }

    @objc func printPDF(_ sender: Any?) {
        guard session?.document.allowsPrinting == true, commitPendingEdits() else { return }
        pdf.print(with: .shared, autoRotate: true)
    }

    @objc func saveDocument(_ sender: Any?) { Task { _ = await performSave() } }

    @objc func saveDocumentAs(_ sender: Any?) {
        guard let window, let session, commitPendingEdits() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = session.url.deletingLastPathComponent()
        panel.nameFieldStringValue = session.url.lastPathComponent
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { _ = await self?.performSave(to: url) }
        }
    }

    private func performSave(to url: URL? = nil) async -> Bool {
        guard commitPendingEdits() else { return false }
        if let saveTask { return await saveTask.value }
        guard let session else { return true }
        let task = Task { [weak self] in
            do {
                try await session.save(to: url)
                return true
            } catch {
                if let window = self?.window { _ = await NSAlert(error: error).beginSheetModal(for: window) }
                return false
            }
        }
        saveTask = task
        let result = await task.value
        saveTask = nil
        return result
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { session?.undoManager }

    @discardableResult
    func commitPendingEdits() -> Bool {
        guard sidebar.bookmarks.commitEditing() else { return false }
        sidebar.annotations.commitAnnotationEdits()
        pdf.commitEditing()
        return true
    }

    func approveClosing() async -> Bool {
        guard commitPendingEdits() else { return false }
        if let saveTask, !(await saveTask.value) { return false }
        guard let session, session.isDirty, let window else { return true }
        let alert = NSAlert()
        alert.messageText = "Save changes to “\(session.url.lastPathComponent)”?"
        alert.informativeText = "Closing without saving discards your changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Changes")
        let choice = await alert.beginSheetModal(for: window)
        switch choice {
        case .alertFirstButtonReturn: return await performSave() && !session.isDirty
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard commitPendingEdits() else { return false }
        guard session?.isDirty == true || saveTask != nil else { return true }
        guard !closePromptPending else { return false }
        closePromptPending = true
        Task {
            if await approveClosing() { sender.close() }
            closePromptPending = false
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if let session { saveReadingState(for: session) }
        snapshots.cancel()
        pageGrid.stopPrefetch()
        sidebar.search.cancelSearch()
        sidebar.thumbnails.stopRendering()
        sidebar.thumbnails.trimMemory(aggressive: true)
        if let conversionSheet { Task { await conversionSheet.cancelExport() } }
        onClose?()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        sidebar.thumbnails.trimMemory(aggressive: false)
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        if sidebar.selectedTab == .thumbnails, sidebarItem?.isCollapsed == false { sidebar.thumbnails.resumeRendering() }
        if isShowingPageGrid { pageGrid.reload() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(switchSidebar(_:)) {
            menuItem.state = !sidebarItem.isCollapsed && sidebar.selectedTab.rawValue == menuItem.tag ? .on : .off
        } else if menuItem.action == #selector(selectMode(_:)) {
            menuItem.state = !isShowingPageGrid && layoutPicker.selectedSegment == menuItem.tag ? .on : .off
        } else if menuItem.action == #selector(toggleBookMode(_:)) {
            menuItem.state = pdf.displaysAsBook ? .on : .off
        } else if menuItem.action == #selector(togglePageGrid(_:)) {
            menuItem.state = isShowingPageGrid ? .on : .off
        } else if menuItem.action == #selector(toggleMarkupBar(_:)) {
            menuItem.state = isMarkupBarVisible ? .on : .off
        } else if menuItem.action == #selector(togglePanMode(_:)) {
            menuItem.state = pdf.isPanMode ? .on : .off
        } else if menuItem.action == #selector(selectReadingTheme(_:)) {
            menuItem.state = pdf.readingTheme.rawValue == menuItem.tag ? .on : .off
        } else if menuItem.action == #selector(chooseAnnotationTool(_:)) {
            menuItem.state = AnnotationTool.allCases.firstIndex(of: pdf.tool) == menuItem.tag ? .on : .off
            let responder = NSApp.keyWindow?.firstResponder ?? window?.firstResponder
            if menuItem.keyEquivalent == "\u{1b}", (responder as? NSTextView)?.isEditable == true {
                return false
            }
        } else if menuItem.action == #selector(chooseAnnotationColor(_:)) {
            menuItem.state = AnnotationColor.allCases.firstIndex(of: pdf.annotationColor) == menuItem.tag ? .on : .off
        }
        return enabled(menuItem.action)
    }

    func enabled(_ action: Selector?) -> Bool {
        guard let session else { return false }
        switch action {
        case #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)): return !session.isSaving
        case #selector(exportDocument(_:)): return session.document.pageCount > 0 && window?.attachedSheet == nil
        case #selector(showDocumentInfo(_:)): return window?.attachedSheet == nil
        case #selector(printPDF(_:)): return session.document.pageCount > 0 && session.document.allowsPrinting
        case #selector(rotatePageRight(_:)), #selector(rotatePageLeft(_:)), #selector(insertPDF(_:)),
             #selector(extractPages(_:)), #selector(duplicatePage(_:)), #selector(insertBlankPage(_:)):
            return currentPageID != nil
        case #selector(deleteCurrentPage(_:)): return currentPageID != nil && session.document.pageCount > 1
        case #selector(previousPage(_:)): return !isShowingPageGrid && pdf.canGoToPreviousPage
        case #selector(nextPage(_:)): return !isShowingPageGrid && pdf.canGoToNextPage
        case #selector(firstPage(_:)): return session.document.pageCount > 0
        case #selector(lastPage(_:)): return session.document.pageCount > 0
        case #selector(goBackInHistory(_:)): return history.canGoBack
        case #selector(goForwardInHistory(_:)): return history.canGoForward
        case #selector(zoomIn(_:)): return !isShowingPageGrid && pdf.canZoomIn
        case #selector(zoomOut(_:)): return !isShowingPageGrid && pdf.canZoomOut
        case #selector(actualSize(_:)), #selector(fitWidth(_:)), #selector(fitPage(_:)), #selector(selectZoomPreset(_:)):
            return !isShowingPageGrid
        case #selector(toggleBookMode(_:)):
            return pdf.displayMode == .twoUp || pdf.displayMode == .twoUpContinuous
        case #selector(addBookmarkFromView(_:)): return pdf.currentPage != nil
        case #selector(indentSelectedBookmark(_:)): return sidebar.bookmarks.canIndent
        case #selector(outdentSelectedBookmark(_:)): return sidebar.bookmarks.canOutdent
        case #selector(markupSelection(_:)): return !isShowingPageGrid && pdf.currentSelection?.string?.isEmpty == false
        default: return true
        }
    }
}
