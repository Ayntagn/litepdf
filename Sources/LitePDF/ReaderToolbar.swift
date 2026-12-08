import AppKit

private extension NSToolbarItem.Identifier {
    static let sidebar = Self("reader.sidebar")
    static let history = Self("reader.history")
    static let previous = Self("reader.previous")
    static let page = Self("reader.page")
    static let next = Self("reader.next")
    static let zoomOut = Self("reader.zoomOut")
    static let zoomIn = Self("reader.zoomIn")
    static let fitWidth = Self("reader.fitWidth")
    static let fitPage = Self("reader.fitPage")
    static let layout = Self("reader.layout")
    static let pageGrid = Self("reader.pageGrid")
    static let markupToggle = Self("reader.markupToggle")
    static let panTool = Self("reader.panTool")
    static let readingTheme = Self("reader.readingTheme")
    static let annotationTool = Self("reader.annotationTool")
    static let annotationColor = Self("reader.annotationColor")
    static let search = Self("reader.search")
    static let save = Self("reader.save")
    static let export = Self("reader.export")
}

extension ReaderWindowController: NSToolbarDelegate, NSToolbarItemValidation {
    func configureToolbar() {
        pageField.alignment = .right
        pageField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        pageField.controlSize = .small
        pageField.cell?.sendsActionOnEndEditing = false
        pageField.target = self
        pageField.action = #selector(jumpToPage(_:))
        pageField.setAccessibilityLabel("Page number")
        pageTotal.font = pageField.font
        pageTotal.textColor = .secondaryLabelColor

        let modeSpecs: [(String, String)] = [
            ("Single Page", "rectangle.portrait"),
            ("Continuous", "rectangle.grid.1x2"),
            ("Two-Up", "rectangle.split.2x1"),
            ("Two-Up Continuous", "square.grid.2x2")
        ]
        layoutPicker.segmentCount = modeSpecs.count
        layoutPicker.trackingMode = .selectOne
        for (idx, (title, symbol)) in modeSpecs.enumerated() {
            layoutPicker.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: title), forSegment: idx)
            layoutPicker.setToolTip(title, forSegment: idx)
            layoutPicker.setWidth(28, forSegment: idx)
        }
        layoutPicker.target = self
        layoutPicker.action = #selector(selectMode(_:))
        layoutPicker.selectedSegment = 1
        layoutPicker.setAccessibilityLabel("Page display mode")

        historyPicker.segmentCount = 2
        historyPicker.trackingMode = .momentary
        historyPicker.setImage(NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: "Back"), forSegment: 0)
        historyPicker.setImage(NSImage(systemSymbolName: "chevron.forward", accessibilityDescription: "Forward"), forSegment: 1)
        historyPicker.setToolTip("Back in History", forSegment: 0)
        historyPicker.setToolTip("Forward in History", forSegment: 1)
        historyPicker.setWidth(26, forSegment: 0)
        historyPicker.setWidth(26, forSegment: 1)
        historyPicker.target = self
        historyPicker.action = #selector(historySegmentClicked(_:))
        historyPicker.setAccessibilityLabel("Navigation history")

        let toolbar = NSToolbar(identifier: "LitePDF Reader v3")
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.delegate = self
        window?.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebar, .history, .page, .flexibleSpace,
         .zoomOut, .zoomIn, .layout, .pageGrid, .flexibleSpace,
         .markupToggle, .readingTheme, .search, .export]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [
            .previous, .next, .fitWidth, .fitPage, .panTool, .annotationTool, .annotationColor, .save, .space
        ]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == .annotationTool || id == .annotationColor || id == .readingTheme {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            if id == .annotationTool {
                item.label = "Annotation Tool"
                item.menu = NSMenu(title: item.label)
                for (index, tool) in AnnotationTool.allCases.enumerated() {
                    let option = item.menu.addItem(withTitle: tool.title, action: #selector(chooseAnnotationTool(_:)), keyEquivalent: "")
                    option.image = NSImage(systemSymbolName: tool.symbolName, accessibilityDescription: nil)
                    option.target = self
                    option.tag = index
                }
                item.image = NSImage(systemSymbolName: pdf.tool.symbolName, accessibilityDescription: pdf.tool.title)
                if flag { annotationToolItem = item }
            } else if id == .annotationColor {
                item.label = "Annotation Color"
                item.menu = NSMenu(title: item.label)
                for (index, color) in AnnotationColor.allCases.enumerated() {
                    let option = item.menu.addItem(withTitle: color.title, action: #selector(chooseAnnotationColor(_:)), keyEquivalent: "")
                    option.image = color.swatch
                    option.target = self
                    option.tag = index
                }
                item.image = pdf.annotationColor.swatch
                if flag { annotationColorItem = item }
            } else {
                item.label = "Reading Theme"
                item.menu = NSMenu(title: item.label)
                for theme in ReadingTheme.allCases {
                    let option = item.menu.addItem(withTitle: theme.title, action: #selector(selectReadingTheme(_:)), keyEquivalent: "")
                    option.target = self
                    option.tag = theme.rawValue
                }
                item.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: item.label)
                item.toolTip = "Reading Theme"
                if flag { readingThemeItem = item }
            }
            item.isBordered = true
            item.isEnabled = session != nil
            item.autovalidates = false
            refreshAnnotationToolbar()
            return item
        }
        let item = NSToolbarItem(itemIdentifier: id)
        let label: String
        let symbol: String
        let action: Selector
        switch id {
        case .sidebar: (label, symbol, action) = ("Toggle Sidebar", "sidebar.left", #selector(toggleSidebar(_:)))
        case .previous: (label, symbol, action) = ("Previous Page", "chevron.left", #selector(previousPage(_:)))
        case .next: (label, symbol, action) = ("Next Page", "chevron.right", #selector(nextPage(_:)))
        case .zoomIn: (label, symbol, action) = ("Zoom In", "plus.magnifyingglass", #selector(zoomIn(_:)))
        case .zoomOut: (label, symbol, action) = ("Zoom Out", "minus.magnifyingglass", #selector(zoomOut(_:)))
        case .fitWidth: (label, symbol, action) = ("Fit Width", "arrow.left.and.right", #selector(fitWidth(_:)))
        case .fitPage: (label, symbol, action) = ("Fit Page", "arrow.up.left.and.arrow.down.right", #selector(fitPage(_:)))
        case .pageGrid: (label, symbol, action) = ("Page Overview", "square.grid.3x3", #selector(togglePageGrid(_:)))
        case .markupToggle: (label, symbol, action) = ("Markup", "pencil.tip.crop.circle", #selector(toggleMarkupBar(_:)))
        case .panTool: (label, symbol, action) = ("Hand Tool", "hand.raised", #selector(togglePanMode(_:)))
        case .search: (label, symbol, action) = ("Search", "magnifyingglass", #selector(findInDocument(_:)))
        case .export: (label, symbol, action) = ("Export", "square.and.arrow.up", #selector(exportDocument(_:)))
        case .save: (label, symbol, action) = ("Save", "square.and.arrow.down", #selector(saveDocument(_:)))
        case .history:
            item.label = "History"
            guard flag else {
                item.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: item.label)
                return item
            }
            item.view = historyPicker
            let popup = NSMenuItem(title: item.label, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: item.label)
            submenu.addItem(withTitle: "Back", action: #selector(goBackInHistory(_:)), keyEquivalent: "").target = self
            submenu.addItem(withTitle: "Forward", action: #selector(goForwardInHistory(_:)), keyEquivalent: "").target = self
            popup.submenu = submenu
            item.menuFormRepresentation = popup
            return item
        case .layout:
            item.label = "Display Mode"
            guard flag else {
                item.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: item.label)
                return item
            }
            item.view = layoutPicker
            let popup = NSMenuItem(title: item.label, action: nil, keyEquivalent: "")
            let modes = NSMenu(title: item.label)
            for (index, title) in ["Single Page", "Continuous", "Two-Up", "Two-Up Continuous"].enumerated() {
                let mode = modes.addItem(withTitle: title, action: #selector(selectMode(_:)), keyEquivalent: "")
                mode.target = self
                mode.tag = index
            }
            modes.addItem(.separator())
            let book = modes.addItem(withTitle: "Book Mode", action: #selector(toggleBookMode(_:)), keyEquivalent: "")
            book.target = self
            popup.submenu = modes
            item.menuFormRepresentation = popup
            return item
        case .page:
            item.label = "Page"
            guard flag else {
                item.image = NSImage(systemSymbolName: "number", accessibilityDescription: item.label)
                return item
            }
            let pair = NSStackView(views: [pageField, pageTotal])
            pair.spacing = 5
            pageField.widthAnchor.constraint(equalToConstant: 47).isActive = true
            item.view = pair
            item.visibilityPriority = .high
            let jump = NSMenuItem(title: "Go to Page…", action: #selector(focusPageField(_:)), keyEquivalent: "")
            jump.target = self
            item.menuFormRepresentation = jump
            return item
        default: return nil
        }
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.isBordered = true
        if id == .save && flag { saveItem = item }
        if id == .pageGrid && flag { pageGridItem = item }
        if id == .markupToggle && flag { markupToggleItem = item }
        if id == .panTool && flag { panToolItem = item }
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { enabled(item.action) }

    func refreshAnnotationToolbar() {
        annotationToolItem?.image = NSImage(systemSymbolName: pdf.tool.symbolName, accessibilityDescription: pdf.tool.title)
        annotationToolItem?.toolTip = "Annotation tool · \(pdf.tool.title)"
        annotationColorItem?.image = pdf.annotationColor.swatch
        annotationColorItem?.toolTip = "Annotation color · \(pdf.annotationColor.title)"
        annotationToolItem?.isEnabled = session != nil && !isShowingPageGrid
        annotationColorItem?.isEnabled = session != nil && !isShowingPageGrid
        readingThemeItem?.isEnabled = session != nil
        readingThemeItem?.toolTip = "Reading theme · \(pdf.readingTheme.title)"
        for item in readingThemeItem?.menu.items ?? [] {
            item.state = item.tag == pdf.readingTheme.rawValue ? .on : .off
        }
        panToolItem?.image = NSImage(
            systemSymbolName: pdf.isPanMode ? "hand.raised.fill" : "hand.raised",
            accessibilityDescription: "Hand Tool"
        )
        pageGridItem?.image = NSImage(
            systemSymbolName: isShowingPageGrid ? "square.grid.3x3.fill" : "square.grid.3x3",
            accessibilityDescription: "Page Overview"
        )
        markupToggleItem?.image = NSImage(
            systemSymbolName: isMarkupBarVisible ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle",
            accessibilityDescription: "Markup Toolbar"
        )
        markupToggleItem?.toolTip = isMarkupBarVisible ? "Hide Markup Toolbar (⇧⌘A)" : "Show Markup Toolbar (⇧⌘A)"
        historyPicker.setEnabled(session != nil && history.canGoBack, forSegment: 0)
        historyPicker.setEnabled(session != nil && history.canGoForward, forSegment: 1)
        syncMarkupBar()
    }
}

private extension AnnotationColor {
    var swatch: NSImage? {
        NSImage(systemSymbolName: "circle.fill", accessibilityDescription: title)?
            .withSymbolConfiguration(.init(paletteColors: [nsColor]))
    }
}
