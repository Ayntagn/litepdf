import AppKit
import Conversion
import DocumentStore
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var windows: [ReaderWindowController] = []
    private var imageJobs: [UUID: Task<ConversionResult, any Error>] = [:]
    private var confirmingQuit = false
    private let arguments: [String]
    private var recentMenu: NSMenu?

    init(arguments: [String]) { self.arguments = arguments }

    private var frontReader: ReaderWindowController? {
        NSApp.mainWindow?.windowController as? ReaderWindowController ?? windows.first
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(createPDFFromImages(_:)) {
            return !confirmingQuit && frontReader?.window?.attachedSheet == nil
        }
        return true
    }

    func applicationWillFinishLaunching(_ notification: Notification) { makeMenu() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for path in arguments where !path.hasPrefix("-psn_") { open(URL(fileURLWithPath: path)) }
        if windows.isEmpty { _ = makeWindow() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if windows.isEmpty { _ = makeWindow() }
        else if !flag { windows.first?.showWindow(nil) }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { open(url) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard windows.allSatisfy({ $0.commitPendingEdits() }) else { return .terminateCancel }
        let affected = windows.filter { $0.session?.isDirty == true || $0.session?.isSaving == true }
        let exportSheets = windows.compactMap(\.conversionSheet)
        let jobs = Array(imageJobs.values)
        guard !affected.isEmpty || exportSheets.contains(where: \.isExporting) || !jobs.isEmpty else { return .terminateNow }
        guard !confirmingQuit else { return .terminateLater }
        confirmingQuit = true
        Task {
            for job in jobs { job.cancel() }
            for sheet in exportSheets {
                await sheet.cancelExport()
                if let panel = sheet.window { panel.sheetParent?.endSheet(panel) }
            }
            for job in jobs { _ = await job.result }
            for controller in affected {
                controller.showWindow(nil)
                if !(await controller.approveClosing()) {
                    confirmingQuit = false
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            confirmingQuit = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc func openPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { [weak self] result in
            if result == .OK { for url in panel.urls { self?.open(url) } }
        }
    }

    @objc func createPDFFromImages(_ sender: Any?) {
        let reader = frontReader ?? makeWindow()
        guard let window = reader.window, window.attachedSheet == nil else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .gif, .bmp]
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.prompt = "Choose Images"
        Task {
            guard await picker.beginSheetModal(for: window) == .OK, let first = picker.urls.first else { return }
            let images = picker.urls
            let save = NSSavePanel()
            save.allowedContentTypes = [.pdf]
            save.directoryURL = first.deletingLastPathComponent()
            save.nameFieldStringValue = first.deletingPathExtension().lastPathComponent + ".pdf"
            while await save.beginSheetModal(for: window) == .OK, let destination = save.url {
                if windows.contains(where: { $0.session?.isEditingFile(at: destination) == true }) {
                    save.message = "“\(destination.lastPathComponent)” is open in LitePDF. Choose another name."
                    continue
                }
                await createPDF(from: images, to: destination, in: window)
                return
            }
        }
    }

    private func createPDF(from images: [URL], to destination: URL, in window: NSWindow) async {
        let alert = NSAlert()
        alert.messageText = "Creating \(destination.lastPathComponent)"
        let progress = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 265, height: 12))
        progress.style = .bar
        progress.isIndeterminate = false
        progress.maxValue = Double(images.count)
        alert.accessoryView = progress
        alert.addButton(withTitle: "Cancel")
        let id = UUID()
        let task = Task {
            try await ImagesToPDFConverter.convert(images, to: destination) { update in
                Task { @MainActor in
                    progress.doubleValue = max(progress.doubleValue, Double(update.completedPages))
                }
            }
        }
        imageJobs[id] = task
        alert.beginSheetModal(for: window) { response in
            if response != .stop { task.cancel() }
        }
        let result = await task.result
        imageJobs[id] = nil
        if let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .stop) }
        switch result {
        case .success:
            open(destination)
        case .failure(let error) where !(error is CancellationError):
            _ = await NSAlert(error: error).beginSheetModal(for: window)
        default: break
        }
    }

    func open(_ url: URL, password: String? = nil, inNewWindow: Bool = false) {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existing = windows.first(where: { $0.session?.url.standardizedFileURL.resolvingSymlinksInPath() == canonical }) {
            existing.showWindow(nil)
            return
        }
        do {
            let session = try DocumentSession(url: canonical, password: password)
            let reusable = windows.first(where: { $0.session == nil })
            let controller = reusable ?? makeWindow(tabbedWith: inNewWindow ? nil : frontReader?.window)
            controller.display(session)
            controller.showWindow(nil)
            for empty in windows where empty.session == nil { empty.refreshRecentWelcomeList() }
        } catch DocumentStoreError.locked {
            promptPasswordAndOpen(canonical, failedAttempt: password != nil, inNewWindow: inNewWindow)
        } catch {
            NSApp.presentError(error)
        }
    }

    private func promptPasswordAndOpen(_ url: URL, failedAttempt: Bool, inNewWindow: Bool) {
        let alert = NSAlert()
        alert.messageText = "“\(url.lastPathComponent)” is password-protected"
        alert.informativeText = failedAttempt
            ? "The password was incorrect. Please try again."
            : "Enter the password to unlock and open this PDF."
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Password"
        field.setAccessibilityLabel("PDF Password")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let host = frontReader?.window
        if let host, host.isVisible, host.attachedSheet == nil {
            alert.beginSheetModal(for: host) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.open(url, password: field.stringValue, inNewWindow: inNewWindow)
            }
        } else {
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            open(url, password: field.stringValue, inNewWindow: inNewWindow)
        }
    }

    @objc func newWindow(_ sender: Any?) {
        _ = makeWindow(tabbedWith: nil)
    }

    @objc func newTab(_ sender: Any?) {
        _ = makeWindow(tabbedWith: frontReader?.window)
    }

    @objc private func openRecentDocument(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        open(url)
    }

    @objc private func clearRecentDocuments(_ sender: Any?) {
        ReadingPreferencesStore.shared.clearRecent()
        for empty in windows where empty.session == nil { empty.refreshRecentWelcomeList() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        let recents = ReadingPreferencesStore.shared.recentURLs()
        if recents.isEmpty {
            let none = menu.addItem(withTitle: "No Recent Documents", action: nil, keyEquivalent: "")
            none.isEnabled = false
        } else {
            for url in recents {
                let item = menu.addItem(withTitle: url.lastPathComponent, action: #selector(openRecentDocument(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
                item.toolTip = url.path
            }
            menu.addItem(.separator())
            let clear = menu.addItem(withTitle: "Clear Menu", action: #selector(clearRecentDocuments(_:)), keyEquivalent: "")
            clear.target = self
        }
    }

    @discardableResult
    private func makeWindow(tabbedWith parent: NSWindow? = nil) -> ReaderWindowController {
        let controller = ReaderWindowController()
        controller.onOpen = { [weak self] url in self?.open(url) }
        controller.onClose = { [weak self, weak controller] in self?.windows.removeAll { $0 === controller } }
        windows.append(controller)
        if let parent, let child = controller.window {
            parent.addTabbedWindow(child, ordered: .above)
        }
        controller.showWindow(nil)
        return controller
    }

    @objc private func showHelp(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "LitePDF Help"
        alert.informativeText = "Open a PDF with ⌘O or drop it into a reader window. Jump to a page in the toolbar. Use ⌥⌘1–4 for thumbnails, bookmarks, annotations and search. Use ⌘G and ⇧⌘G to move between matches."
        alert.addButton(withTitle: "OK")
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private func makeMenu() {
        let main = NSMenu()

        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }

        @discardableResult
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            return item
        }

        let app = menu("LitePDF")
        add(app, "About LitePDF", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        app.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        app.addItem(servicesItem)
        NSApp.servicesMenu = services
        app.addItem(.separator())
        add(app, "Hide LitePDF", #selector(NSApplication.hide(_:)), "h")
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.option, .command])
        add(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        add(app, "Quit LitePDF", #selector(NSApplication.terminate(_:)), "q")

        let file = menu("File")
        add(file, "New Window", #selector(newWindow(_:)), "n", target: self)
        add(file, "New Tab", #selector(newTab(_:)), "t", target: self)
        add(file, "Open…", #selector(openPanel(_:)), "o", target: self)
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let recents = NSMenu(title: "Open Recent")
        recents.delegate = self
        recentMenu = recents
        recentItem.submenu = recents
        file.addItem(recentItem)
        add(file, "Create PDF from Images…", #selector(createPDFFromImages(_:)), "i", [.shift, .command], target: self)
        file.addItem(.separator())
        add(file, "Save", #selector(ReaderWindowController.saveDocument(_:)), "s")
        add(file, "Save As…", #selector(ReaderWindowController.saveDocumentAs(_:)), "s", [.command, .shift])
        add(file, "Export…", #selector(ReaderWindowController.exportDocument(_:)), "e")
        file.addItem(.separator())
        add(file, "Document Info…", #selector(ReaderWindowController.showDocumentInfo(_:)), "i")
        add(file, "Print…", #selector(ReaderWindowController.printPDF(_:)), "p")
        file.addItem(.separator())
        add(file, "Close Window", #selector(NSWindow.performClose(_:)), "w")

        let edit = menu("Edit")
        add(edit, "Undo", Selector(("undo:")), "z")
        add(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        add(edit, "Cut", #selector(NSText.cut(_:)), "x")
        add(edit, "Copy", #selector(NSText.copy(_:)), "c")
        add(edit, "Paste", #selector(NSText.paste(_:)), "v")
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a")
        edit.addItem(.separator())
        add(edit, "Find…", #selector(ReaderWindowController.findInDocument(_:)), "f")
        add(edit, "Find Next", #selector(ReaderWindowController.findNext(_:)), "g")
        add(edit, "Find Previous", #selector(ReaderWindowController.findPrevious(_:)), "g", [.command, .shift])

        let view = menu("View")
        add(view, "Toggle Sidebar", #selector(ReaderWindowController.toggleSidebar(_:)), "s", [.command, .control])
        for tab in SidebarTab.allCases {
            add(view, tab.title, #selector(ReaderWindowController.switchSidebar(_:)),
                String(tab.rawValue + 1), [.command, .option]).tag = tab.rawValue
        }
        view.addItem(.separator())
        add(view, "Zoom In", #selector(ReaderWindowController.zoomIn(_:)), "+")
        add(view, "Zoom Out", #selector(ReaderWindowController.zoomOut(_:)), "-")
        add(view, "Actual Size", #selector(ReaderWindowController.actualSize(_:)), "0")
        add(view, "Fit Width", #selector(ReaderWindowController.fitWidth(_:)))
        add(view, "Fit Page", #selector(ReaderWindowController.fitPage(_:)))
        view.addItem(.separator())
        for (index, title) in ["Single Page", "Continuous", "Two-Up", "Two-Up Continuous"].enumerated() {
            add(view, title, #selector(ReaderWindowController.selectMode(_:)), String(index + 1)).tag = index
        }
        add(view, "Book Mode", #selector(ReaderWindowController.toggleBookMode(_:)))
        add(view, "Page Overview Grid", #selector(ReaderWindowController.togglePageGrid(_:)), "6")
        add(view, "Markup Toolbar", #selector(ReaderWindowController.toggleMarkupBar(_:)), "a", [.shift, .command])
        view.addItem(.separator())
        let themeItem = NSMenuItem(title: "Reading Theme", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu(title: "Reading Theme")
        for theme in ReadingTheme.allCases {
            add(themeMenu, theme.title, #selector(ReaderWindowController.selectReadingTheme(_:))).tag = theme.rawValue
        }
        themeItem.submenu = themeMenu
        view.addItem(themeItem)
        add(view, "Hand Tool", #selector(ReaderWindowController.togglePanMode(_:)))
        view.addItem(.separator())
        add(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])

        let page = menu("Page")
        add(page, "Go to Page…", #selector(ReaderWindowController.focusPageField(_:)), "l")
        add(page, "Previous Page", #selector(ReaderWindowController.previousPage(_:)), "[")
        add(page, "Next Page", #selector(ReaderWindowController.nextPage(_:)), "]")
        add(page, "First Page", #selector(ReaderWindowController.firstPage(_:)), String(UnicodeScalar(NSUpArrowFunctionKey)!), [.option, .command])
        add(page, "Last Page", #selector(ReaderWindowController.lastPage(_:)), String(UnicodeScalar(NSDownArrowFunctionKey)!), [.option, .command])
        page.addItem(.separator())
        add(page, "Back", #selector(ReaderWindowController.goBackInHistory(_:)), String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.control, .command])
        add(page, "Forward", #selector(ReaderWindowController.goForwardInHistory(_:)), String(UnicodeScalar(NSRightArrowFunctionKey)!), [.control, .command])
        page.addItem(.separator())
        add(page, "Rotate Right", #selector(ReaderWindowController.rotatePageRight(_:)), "r")
        add(page, "Rotate Left", #selector(ReaderWindowController.rotatePageLeft(_:)), "r", [.shift, .command])
        add(page, "Duplicate Page", #selector(ReaderWindowController.duplicatePage(_:)))
        add(page, "Insert Blank Page", #selector(ReaderWindowController.insertBlankPage(_:)))
        add(page, "Delete Current Page", #selector(ReaderWindowController.deleteCurrentPage(_:)))
        page.addItem(.separator())
        add(page, "Insert PDF…", #selector(ReaderWindowController.insertPDF(_:)))
        add(page, "Extract Pages…", #selector(ReaderWindowController.extractPages(_:)))

        let bookmarks = menu("Bookmarks")
        add(bookmarks, "Add Bookmark", #selector(ReaderWindowController.addBookmarkFromView(_:)), "d")
        add(bookmarks, "Add Folder", #selector(ReaderWindowController.addBookmarkFolder(_:)), "d", [.command, .shift])
        bookmarks.addItem(.separator())
        add(bookmarks, "Indent Bookmark", #selector(ReaderWindowController.indentSelectedBookmark(_:)))
        add(bookmarks, "Outdent Bookmark", #selector(ReaderWindowController.outdentSelectedBookmark(_:)))

        let tools = menu("Tools")
        let key: [AnnotationTool: String] = [
            .select: "\u{1b}", .highlight: "h", .underline: "u", .strikeOut: "k", .stickyNote: "n", .freeText: "t",
            .rectangle: "r", .ellipse: "e", .line: "l", .arrow: "a", .ink: "i", .eraser: "x"
        ]
        for (index, tool) in AnnotationTool.allCases.enumerated() {
            let option = add(tools, tool.title, #selector(ReaderWindowController.chooseAnnotationTool(_:)),
                             key[tool] ?? "", tool == .select ? [] : [.command, .control])
            option.tag = index
            option.image = NSImage(systemSymbolName: tool.symbolName, accessibilityDescription: nil)
        }
        tools.addItem(.separator())
        for (index, tool) in AnnotationTool.allCases.enumerated() {
            guard let kind = tool.kind, AnnotationFilter.markups.includes(kind) else { continue }
            add(tools, "\(tool.title) Selection", #selector(ReaderWindowController.markupSelection(_:))).tag = index
        }

        let window = menu("Window")
        add(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(window, "Zoom", #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        add(window, "Show Tab Bar", #selector(NSWindow.toggleTabBar(_:)))
        add(window, "Show All Tabs", #selector(NSWindow.toggleTabOverview(_:)))
        add(window, "Select Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "[", [.shift, .command])
        add(window, "Select Next Tab", #selector(NSWindow.selectNextTab(_:)), "]", [.shift, .command])
        add(window, "Move Tab to New Window", #selector(NSWindow.moveTabToNewWindow(_:)))
        add(window, "Merge All Windows", #selector(NSWindow.mergeAllWindows(_:)))
        window.addItem(.separator())
        add(window, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = window
        let help = menu("Help")
        add(help, "LitePDF Help", #selector(showHelp(_:)), "?", target: self)
        NSApp.helpMenu = help
        NSApp.mainMenu = main
    }
}
