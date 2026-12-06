import AppKit
import DocumentStore
import PDFKit
import ReaderCore
import UniformTypeIdentifiers

extension ReaderWindowController {
    var currentPageID: PageID? {
        pdf.currentPage.flatMap { session?.identities.id(for: $0) }
    }

    private func targetPage(_ sender: Any?) -> PageID? {
        if let clicked = (sender as? NSMenuItem)?.representedObject as? PageID { return clicked }
        if let batch = (sender as? NSMenuItem)?.representedObject as? [PageID] { return batch.last }
        return currentPageID
    }

    private func targetPages(_ sender: Any?) -> [PageID] {
        if let batch = (sender as? NSMenuItem)?.representedObject as? [PageID], !batch.isEmpty { return batch }
        if let clicked = (sender as? NSMenuItem)?.representedObject as? PageID { return [clicked] }
        return currentPageID.map { [$0] } ?? []
    }

    @objc func rotatePageRight(_ sender: Any?) { rotatePage(sender, by: 90) }
    @objc func rotatePageLeft(_ sender: Any?) { rotatePage(sender, by: -90) }

    private func rotatePage(_ sender: Any?, by delta: Int) {
        let ids = targetPages(sender)
        guard let session, !ids.isEmpty, commitPendingEdits() else { return }
        do { try session.rotatePages(ids, by: delta) }
        catch { presentPageError(error) }
    }

    @objc func deleteCurrentPage(_ sender: Any?) {
        let ids = targetPages(sender)
        guard let session, !ids.isEmpty, ids.count < session.document.pageCount,
              let firstIndex = ids.compactMap(session.identities.index(of:)).min(), commitPendingEdits() else { return }
        let viewing = currentPageID
        do {
            try session.deletePages(ids)
            let next = viewing.flatMap { session.identities.page(for: $0) }
                ?? session.document.page(at: min(firstIndex, session.document.pageCount - 1))
            pdf.layoutDocumentView()
            if let next { pdf.go(to: next) }
        } catch { presentPageError(error) }
    }

    @objc func duplicatePage(_ sender: Any?) {
        let ids = targetPages(sender)
        guard let session, !ids.isEmpty, commitPendingEdits() else { return }
        do {
            let inserted = try session.duplicatePages(ids)
            if let first = inserted.first, let page = session.identities.page(for: first) {
                pdf.layoutDocumentView()
                pdf.go(to: page)
            }
        } catch { presentPageError(error) }
    }

    @objc func insertBlankPage(_ sender: Any?) {
        guard let session, commitPendingEdits() else { return }
        do {
            let newID = try session.insertBlankPage(after: targetPage(sender))
            if let page = session.identities.page(for: newID) {
                pdf.layoutDocumentView()
                pdf.go(to: page)
            }
        } catch { presentPageError(error) }
    }

    func performGridBatchAction(_ action: PageGridViewController.BatchAction, ids: [PageID]) {
        guard let session, commitPendingEdits() else { return }
        do {
            switch action {
            case .rotateLeft:
                try session.rotatePages(ids, by: -90)
            case .rotateRight:
                try session.rotatePages(ids, by: 90)
            case .duplicate:
                _ = try session.duplicatePages(ids)
            case .insertBlankAfter:
                _ = try session.insertBlankPage(after: ids.last ?? currentPageID)
            case .insertPDFAfter:
                let item = NSMenuItem()
                item.representedObject = ids.last ?? currentPageID
                insertPDF(item)
            case .extract:
                if !ids.isEmpty { chooseExtractionFile(for: ids, in: session) }
            case .delete:
                guard !ids.isEmpty, ids.count < session.document.pageCount else { return }
                try session.deletePages(ids)
            }
        } catch { presentPageError(error) }
    }

    @objc func insertPDF(_ sender: Any?) {
        guard let window, let session, let id = targetPage(sender), commitPendingEdits() else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Insert"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.session === session, response == .OK, let url = panel.url else { return }
            do { try session.insertPages(from: url, after: id) }
            catch { self.presentPageError(error) }
        }
    }

    @objc func extractPages(_ sender: Any?) {
        guard let window, let session, commitPendingEdits() else { return }
        if let batch = (sender as? NSMenuItem)?.representedObject as? [PageID], !batch.isEmpty {
            chooseExtractionFile(for: batch, in: session)
            return
        }
        guard let id = targetPage(sender), let index = session.identities.index(of: id) else { return }
        if (sender as? NSMenuItem)?.representedObject is PageID {
            chooseExtractionFile(for: [id], in: session)
            return
        }
        let order = session.identities.pageIDs
        let range = ExtractionRangePrompt(pageCount: order.count, currentIndex: index)
        range.alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.session === session, response == .alertFirstButtonReturn,
                  !range.indices.isEmpty else { return }
            self.chooseExtractionFile(for: range.indices.map { order[$0] }, in: session)
        }
    }

    private func chooseExtractionFile(for ids: [PageID], in session: DocumentSession) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = session.url.deletingLastPathComponent()
        let stem = session.url.deletingPathExtension().lastPathComponent
        if ids.count == 1, let id = ids.first, let index = session.identities.index(of: id) {
            panel.nameFieldStringValue = "\(stem)-page-\(index + 1).pdf"
        } else {
            panel.nameFieldStringValue = "\(stem)-pages.pdf"
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.session === session, response == .OK, let url = panel.url else { return }
            do { try session.extractPages(ids, to: url) }
            catch { self.presentPageError(error) }
        }
    }

    func presentPageError(_ error: any Error) {
        guard let window else { return }
        NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
    }
}

@MainActor final class ExtractionRangePrompt: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let field = NSTextField()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let pageCount: Int
    private(set) var indices: [Int] = []

    init(pageCount: Int, currentIndex: Int) {
        self.pageCount = pageCount
        super.init()
        alert.messageText = "Extract Pages"
        alert.informativeText = "Enter page numbers or ranges, such as 1-3, 5."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        field.stringValue = String(currentIndex + 1)
        field.setAccessibilityLabel("Pages to extract")
        field.delegate = self
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let stack = NSStackView(views: [field, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.frame.size = NSSize(width: 320, height: 52)
        field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        alert.accessoryView = stack
        alert.window.initialFirstResponder = field
        validate()
    }

    func controlTextDidChange(_ notification: Notification) { validate() }

    private func validate() {
        do {
            indices = try PageRangeParser.parse(field.stringValue, pageCount: pageCount)
            status.stringValue = indices.count == 1 ? "1 page selected" : "\(indices.count) pages selected"
            status.textColor = .secondaryLabelColor
        } catch {
            indices = []
            status.stringValue = error.localizedDescription
            status.textColor = .systemRed
        }
        alert.buttons[0].isEnabled = !indices.isEmpty
    }
}
