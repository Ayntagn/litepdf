import AppKit
import DocumentStore
import PDFKit

/// Native macOS sheet presenting PDF metadata, file attributes, page dimensions, and security permissions.
@MainActor
final class DocumentInfoWindowController: NSWindowController {
    init(session: DocumentSession, currentPage: PDFPage?) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        panel.title = "Document Info"
        super.init(window: panel)
        buildContent(session: session, currentPage: currentPage, in: panel)
    }

    required init?(coder: NSCoder) { nil }

    private func buildContent(session: DocumentSession, currentPage: PDFPage?, in panel: NSPanel) {
        let doc = session.document
        let attrs = doc.documentAttributes ?? [:]
        let url = session.url
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map {
            ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
        } ?? "—"
        let version = "PDF \(doc.majorVersion).\(doc.minorVersion)"
        let pageSizeText: String
        if let page = currentPage ?? doc.page(at: 0) {
            let size = InteractivePDFView.displaySize(of: page)
            let mmW = size.width / 72.0 * 25.4
            let mmH = size.height / 72.0 * 25.4
            pageSizeText = String(format: "%.0f × %.0f pt (%.0f × %.0f mm)", size.width, size.height, mmW, mmH)
        } else {
            pageSizeText = "—"
        }

        func attrString(_ key: PDFDocumentAttribute) -> String {
            if let s = attrs[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return s
            }
            if let arr = attrs[key] as? [String], !arr.isEmpty {
                return arr.joined(separator: ", ")
            }
            if let date = attrs[key] as? Date {
                return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
            }
            return "—"
        }

        let security: String
        if doc.isEncrypted {
            var perms: [String] = []
            if doc.allowsPrinting { perms.append("Print") }
            if doc.allowsCopying { perms.append("Copy") }
            security = "Encrypted (\(perms.isEmpty ? "Restricted" : perms.joined(separator: ", ")))"
        } else {
            security = "Unencrypted"
        }

        let rows: [(String, String)] = [
            ("File", url.lastPathComponent),
            ("Location", url.deletingLastPathComponent().path),
            ("File Size", fileSize),
            ("PDF Version", version),
            ("Pages", "\(doc.pageCount)"),
            ("Page Size", pageSizeText),
            ("Security", security),
            ("Title", attrString(.titleAttribute)),
            ("Author", attrString(.authorAttribute)),
            ("Subject", attrString(.subjectAttribute)),
            ("Keywords", attrString(.keywordsAttribute)),
            ("Creator", attrString(.creatorAttribute)),
            ("Producer", attrString(.producerAttribute)),
            ("Created", attrString(.creationDateAttribute)),
            ("Modified", attrString(.modificationDateAttribute))
        ]

        let gridRows: [[NSView]] = rows.map { title, value in
            let k = NSTextField(labelWithString: title + ":")
            k.alignment = .right
            k.font = .systemFont(ofSize: 12, weight: .medium)
            k.textColor = .secondaryLabelColor
            k.setContentHuggingPriority(.required, for: .horizontal)
            k.widthAnchor.constraint(equalToConstant: 86).isActive = true

            let v = NSTextField(wrappingLabelWithString: value)
            v.font = .systemFont(ofSize: 12)
            v.maximumNumberOfLines = 2
            v.lineBreakMode = .byTruncatingMiddle
            v.isSelectable = true
            v.toolTip = value
            v.preferredMaxLayoutWidth = 316
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return [k, v]
        }

        let grid = NSGridView(views: gridRows)
        grid.rowSpacing = 6
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowAlignment = .firstBaseline

        let close = NSButton(title: "Done", target: self, action: #selector(closeSheet))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\r"

        let footer = NSStackView(views: [NSView(), close])
        let root = NSStackView(views: [grid, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20)
        ])
        panel.contentView = container
        root.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: 460, height: max(340, ceil(root.fittingSize.height))))
    }

    @objc private func closeSheet() {
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            window.close()
        }
    }
}
