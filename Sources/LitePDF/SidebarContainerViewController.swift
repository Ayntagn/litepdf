import AppKit

enum SidebarTab: Int, CaseIterable {
    case thumbnails, bookmarks, annotations, search

    var title: String {
        switch self {
        case .thumbnails: "Thumbnails"
        case .bookmarks: "Bookmarks"
        case .annotations: "Annotations"
        case .search: "Search"
        }
    }

    var symbol: String {
        switch self {
        case .thumbnails: "rectangle.grid.1x2"
        case .bookmarks: "bookmark"
        case .annotations: "text.bubble"
        case .search: "magnifyingglass"
        }
    }
}

final class SidebarContainerViewController: NSViewController {
    let thumbnails = ThumbnailSidebarViewController()
    let search = SearchSidebarViewController()
    let bookmarks = BookmarkSidebarViewController()
    let annotations = AnnotationSidebarViewController()
    private let picker = NSSegmentedControl()
    private let body = NSView()
    private var current: NSViewController?
    private var paneExpanded = true
    private(set) var selectedTab = SidebarTab.thumbnails

    override func loadView() {
        view = NSView()
        picker.segmentCount = SidebarTab.allCases.count
        picker.segmentStyle = .automatic
        picker.trackingMode = .selectOne
        picker.segmentDistribution = .fillEqually
        picker.target = self
        picker.action = #selector(switchTab)
        picker.setAccessibilityLabel("Sidebar sections")
        for tab in SidebarTab.allCases {
            picker.setImage(NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title), forSegment: tab.rawValue)
            picker.setToolTip(tab.title, forSegment: tab.rawValue)
        }
        view.addSubview(picker)
        view.addSubview(body)
        picker.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            picker.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            picker.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            body.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 8),
            body.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        select(selectedTab)
    }

    @objc private func switchTab() {
        if let tab = SidebarTab(rawValue: picker.selectedSegment) { select(tab) }
    }

    func select(_ tab: SidebarTab) {
        selectedTab = tab
        guard isViewLoaded else { return }
        picker.selectedSegment = tab.rawValue
        let next: NSViewController = switch tab {
        case .thumbnails: thumbnails
        case .bookmarks: bookmarks
        case .annotations: annotations
        case .search: search
        }
        guard current !== next else { return }
        if current === thumbnails && paneExpanded { thumbnails.stopRendering() }
        current?.view.removeFromSuperview()
        current?.removeFromParent()
        addChild(next)
        body.fill(with: next.view)
        current = next
        if next === thumbnails && paneExpanded { thumbnails.resumeRendering() }
    }

    func setExpanded(_ expanded: Bool) {
        guard paneExpanded != expanded else { return }
        paneExpanded = expanded
        guard current === thumbnails else { return }
        if expanded { thumbnails.resumeRendering() } else { thumbnails.stopRendering() }
    }

}

extension NSView {
    func fill(with child: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: topAnchor), child.bottomAnchor.constraint(equalTo: bottomAnchor),
            child.leadingAnchor.constraint(equalTo: leadingAnchor), child.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }
}

@MainActor
func sidebarScrollView(for table: NSTableView, title: String) -> NSScrollView {
    table.headerView = nil
    table.style = .inset
    table.usesAlternatingRowBackgroundColors = false
    table.backgroundColor = .clear
    table.setAccessibilityLabel(title)
    table.allowsEmptySelection = true
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    let column = NSTableColumn(identifier: .init("content"))
    column.resizingMask = .autoresizingMask
    column.minWidth = 20
    column.width = 200
    table.addTableColumn(column)
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.documentView = table
    return scroll
}

/// Reusable two-line search result.
final class SidebarTextCell: NSTableCellView {
    let badge = NSTextField(labelWithString: "")
    let detail = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        badge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        badge.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 12)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingTail
        for field in [badge, detail] {
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
        }
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            detail.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 2),
            detail.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            detail.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) { nil }

    static func row(in table: NSTableView, title: String, detail: String) -> SidebarTextCell {
        let id = NSUserInterfaceItemIdentifier("textRow")
        let cell = table.makeView(withIdentifier: id, owner: nil) as? SidebarTextCell ?? SidebarTextCell(frame: .zero)
        cell.identifier = id
        cell.badge.stringValue = title
        cell.detail.stringValue = detail
        cell.toolTip = detail
        return cell
    }
}
