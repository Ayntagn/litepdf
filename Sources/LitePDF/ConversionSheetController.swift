import AppKit
import Conversion
import DocumentStore
import ReaderCore
import UniformTypeIdentifiers

private extension ExportFormat {
    var menuTitle: String {
        switch self {
        case .png: "PNG Images"
        case .jpeg: "JPEG Images"
        case .plainText: "Plain Text (.txt)"
        case .markdown: "Markdown (.md)"
        case .html: "HTML (.html)"
        case .docx: "Word Document (.docx)"
        }
    }

    var usesDirectory: Bool { self == .png || self == .jpeg }

    var fileExtension: String {
        switch self {
        case .plainText: "txt"
        case .markdown: "md"
        default: rawValue
        }
    }

    var fileType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .plainText: .plainText
        case .markdown: UTType(filenameExtension: "md") ?? UTType(importedAs: "net.daringfireball.markdown")
        case .html: .html
        case .docx: UTType(filenameExtension: "docx") ?? UTType(importedAs: "org.openxmlformats.wordprocessingml.document")
        }
    }
}

final class ConversionSheetController: NSWindowController, NSTextFieldDelegate {
    private let session: DocumentSession
    private let currentPageIndex: Int
    private let form = NSStackView()
    let formatPicker = NSPopUpButton()
    let rangePicker = NSSegmentedControl(labels: ["All Pages", "Current Page", "Custom"],
                                         trackingMode: .selectOne, target: nil, action: nil)
    let rangeField = NSTextField()
    let rangeMessage = NSTextField(labelWithString: "")
    let dpiPicker = NSPopUpButton()
    let qualitySlider = NSSlider(value: 85, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let qualityValue = NSTextField(labelWithString: "85%")
    private let imageOptions = NSStackView()
    private let qualityOptions = NSStackView()
    let progress = NSProgressIndicator()
    let status = NSTextField(wrappingLabelWithString: "")
    let exportButton = NSButton(title: "Export…", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let revealButton = NSButton(title: "Reveal in Finder", target: nil, action: nil)
    private var job: (id: UUID, task: Task<Void, Never>)?
    var isExporting: Bool { job != nil }
    private(set) var result: ConversionResult?

    init(session: DocumentSession, currentPageIndex: Int) {
        self.session = session
        self.currentPageIndex = currentPageIndex
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: 280),
                            styleMask: [.titled], backing: .buffered, defer: true)
        panel.title = "Export PDF"
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        makeForm(in: panel)
        updateOptions()
    }

    required init?(coder: NSCoder) { nil }

    private var format: ExportFormat { ExportFormat.allCases[formatPicker.indexOfSelectedItem] }

    private func pageIndices() throws -> [Int] {
        let count = session.document.pageCount
        guard count > 0 else { throw PageRangeError.noPages }
        switch rangePicker.selectedSegment {
        case 0: return Array(0..<count)
        case 1: return try PageRangeParser.parse(String(currentPageIndex + 1), pageCount: count)
        default: return try PageRangeParser.parse(rangeField.stringValue, pageCount: count)
        }
    }

    private func makeForm(in panel: NSPanel) {
        guard let content = panel.contentView else { return }
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 10
        form.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(form)
        NSLayoutConstraint.activate([
            form.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            form.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            form.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22)
        ])

        func row(_ label: String, _ control: NSView) -> NSStackView {
            let field = NSTextField(labelWithString: label)
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 64).isActive = true
            control.setAccessibilityLabel(label)
            let row = NSStackView(views: [field, control])
            row.spacing = 12
            return row
        }

        formatPicker.addItems(withTitles: ExportFormat.allCases.map(\.menuTitle))
        formatPicker.target = self
        formatPicker.action = #selector(optionsChanged)
        form.addArrangedSubview(row("Format", formatPicker))

        rangePicker.selectedSegment = 0
        rangePicker.target = self
        rangePicker.action = #selector(optionsChanged)
        form.addArrangedSubview(row("Pages", rangePicker))
        rangeField.placeholderString = "1, 3-5"
        rangeField.stringValue = String(currentPageIndex + 1)
        rangeField.delegate = self
        rangeField.setAccessibilityLabel("Custom page range")
        rangeField.widthAnchor.constraint(equalToConstant: 140).isActive = true
        rangeMessage.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        rangeMessage.lineBreakMode = .byTruncatingTail
        let rangeDetails = NSStackView(views: [rangeField, rangeMessage])
        rangeDetails.spacing = 8
        form.addArrangedSubview(rangeDetails)

        for dpi in [72, 144, 200, 300] {
            dpiPicker.addItem(withTitle: String(dpi))
            dpiPicker.lastItem?.tag = dpi
        }
        dpiPicker.selectItem(withTag: 144)
        imageOptions.addArrangedSubview(row("DPI", dpiPicker))
        let qualityLabel = NSTextField(labelWithString: "JPEG Quality")
        qualitySlider.setAccessibilityLabel("JPEG quality")
        qualitySlider.widthAnchor.constraint(equalToConstant: 100).isActive = true
        qualitySlider.target = self
        qualitySlider.action = #selector(qualityChanged)
        qualitySlider.isContinuous = true
        qualityValue.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        qualityValue.widthAnchor.constraint(equalToConstant: 38).isActive = true
        for control in [qualityLabel, qualitySlider, qualityValue] as [NSView] {
            qualityOptions.addArrangedSubview(control)
        }
        imageOptions.spacing = 16
        imageOptions.addArrangedSubview(qualityOptions)
        form.addArrangedSubview(imageOptions)

        progress.style = .bar
        progress.isIndeterminate = false
        progress.setAccessibilityLabel("Export progress")
        form.addArrangedSubview(progress)
        status.preferredMaxLayoutWidth = 446
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        form.addArrangedSubview(status)

        for button in [cancelButton, exportButton, revealButton] { button.target = self }
        cancelButton.action = #selector(cancelOrClose)
        exportButton.action = #selector(chooseDestination)
        revealButton.action = #selector(reveal)
        cancelButton.keyEquivalent = "\u{1b}"
        exportButton.keyEquivalent = "\r"
        let actions = NSStackView(views: [NSView(), revealButton, cancelButton, exportButton])
        form.addArrangedSubview(actions)
        for item in [progress, status, actions] as [NSView] {
            item.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        }
        rangeDetails.widthAnchor.constraint(lessThanOrEqualTo: form.widthAnchor).isActive = true
    }

    func controlTextDidChange(_ notification: Notification) { updateOptions() }

    @objc private func optionsChanged() { updateOptions() }

    @objc private func qualityChanged() {
        qualityValue.stringValue = "\(Int(qualitySlider.doubleValue.rounded()))%"
    }

    private func updateOptions() {
        let editable = job == nil && result == nil
        for control in [formatPicker, rangePicker, rangeField, dpiPicker, qualitySlider] as [NSControl] {
            control.isEnabled = editable
        }
        rangeField.isHidden = rangePicker.selectedSegment != 2
        imageOptions.isHidden = !format.usesDirectory
        qualityOptions.isHidden = format != .jpeg
        do {
            let count = try pageIndices().count
            rangeMessage.stringValue = Self.pageCountText(count)
            rangeMessage.textColor = .secondaryLabelColor
            exportButton.isEnabled = editable
        } catch {
            rangeMessage.stringValue = error.localizedDescription
            rangeMessage.textColor = .systemRed
            exportButton.isEnabled = false
        }
        rangeMessage.toolTip = rangeMessage.stringValue
        exportButton.isHidden = !editable
        progress.isHidden = job == nil
        status.isHidden = status.stringValue.isEmpty
        revealButton.isHidden = result == nil
        cancelButton.title = result == nil ? "Cancel" : "Done"
        cancelButton.isEnabled = job?.task.isCancelled != true
        window?.defaultButtonCell = result == nil ? (editable ? exportButton.cell as? NSButtonCell : nil)
                                                   : cancelButton.cell as? NSButtonCell
        form.layoutSubtreeIfNeeded()
        window?.setContentSize(NSSize(width: 490, height: ceil(form.fittingSize.height) + 40))
    }

    private static func pageCountText(_ count: Int) -> String { "\(count) \(count == 1 ? "page" : "pages")" }

    @objc private func chooseDestination() {
        guard let window, job == nil, result == nil, exportButton.isEnabled else { return }
        let panel: NSSavePanel
        if format.usesDirectory {
            let folder = NSOpenPanel()
            folder.canChooseFiles = false
            folder.canChooseDirectories = true
            folder.canCreateDirectories = true
            folder.prompt = "Export Here"
            panel = folder
        } else {
            panel = NSSavePanel()
            panel.allowedContentTypes = [format.fileType]
            let stem = session.url.deletingPathExtension().lastPathComponent
            panel.nameFieldStringValue = stem + "." + format.fileExtension
            panel.prompt = "Export"
        }
        panel.directoryURL = session.url.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            self?.startExport(to: destination)
        }
    }

    @discardableResult
    func startExport(to destination: URL) -> Task<Void, Never>? {
        guard job == nil, result == nil, let pages = try? pageIndices() else { return nil }
        let format = self.format
        let title = session.url.deletingPathExtension().lastPathComponent
        let config = ImageExportConfig(dpi: dpiPicker.selectedTag(), jpegQuality: qualitySlider.doubleValue / 100)
        let id = UUID()
        progress.maxValue = Double(pages.count)
        progress.doubleValue = 0
        status.textColor = .secondaryLabelColor
        status.stringValue = "Preparing document…"
        let task = Task { [self] in
            do {
                try Task.checkCancellation()
                let data = try await session.snapshotData()
                try Task.checkCancellation()
                let request = ConversionRequest(sourceData: data, format: format, pageIndices: pages,
                                                destinationURL: destination, imageConfig: config, documentTitle: title,
                                                password: session.unlockPassword)
                let exported = try await ConversionWorker.convert(request) { [weak self] update in
                    Task { @MainActor in self?.showProgress(update, for: id) }
                }
                result = exported
                progress.doubleValue = Double(exported.exportedPages)
                status.stringValue = "Exported \(Self.pageCountText(exported.exportedPages)) to “\(destination.lastPathComponent)”."
            } catch is CancellationError {
                status.stringValue = "Export canceled."
            } catch {
                status.stringValue = error.localizedDescription
                status.textColor = .systemRed
            }
            job = nil
            updateOptions()
        }
        job = (id, task)
        updateOptions()
        return task
    }

    private func showProgress(_ update: ConversionProgress, for id: UUID) {
        guard job?.id == id, job?.task.isCancelled == false,
              Double(update.completedPages) >= progress.doubleValue else { return }
        progress.doubleValue = Double(update.completedPages)
        status.stringValue = update.message
    }

    @objc private func cancelOrClose() {
        if let job {
            job.task.cancel()
            cancelButton.isEnabled = false
            status.stringValue = "Canceling export…"
        } else if let window {
            window.sheetParent?.endSheet(window)
        }
    }

    func cancelExport() async {
        if let job {
            job.task.cancel()
            await job.task.value
        }
    }

    @objc private func reveal() {
        if let result { NSWorkspace.shared.activateFileViewerSelecting(result.outputURLs) }
    }
}
