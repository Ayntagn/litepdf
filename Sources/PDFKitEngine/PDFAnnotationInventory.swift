import PDFKit

/// A structural PDFKit write can drop /NM on any annotation, including links and widgets.
public struct PDFAnnotationInventory: Sendable {
    private struct Entry: Sendable {
        let type: String?
        let bounds: CGRect
        let name: String?
        let contents: String?
        let fractionalAppearance: String?
    }
    private let entries: [Entry]
    package var mayHavePopups: Bool { entries.contains { $0.type == "Text" || $0.type == "Popup" } }
    public var isEmpty: Bool { entries.isEmpty }
    public static let empty = PDFAnnotationInventory()

    private init() {
        entries = []
    }

    public init(page: PDFPage) {
        PDFAnnotationCodec.restorePersistedProperties(on: page)
        entries = page.annotations.map { annotation in
            let appearance = annotation.type == "FreeText"
                ? PDFAnnotationCodec.fractionalAppearance(annotation.value(forAnnotationKey: .defaultAppearance) as? String)
                : nil
            return Entry(type: annotation.type, bounds: annotation.bounds, name: Self.name(of: annotation),
                         contents: annotation.contents, fractionalAppearance: appearance)
        }
    }

    /// Match in stacking order within each (subtype, bounds) group. Include unnamed members
    /// of a group so two overlapping annotations cannot acquire each other's ID.
    /// Returns true if any ID or fractional appearance string had to be mutated on the page.
    @discardableResult
    public func check(on page: PDFPage, at pageIndex: Int, restoringIDs: Bool) throws -> Bool {
        if entries.isEmpty && page.annotations.isEmpty { return false }
        PDFAnnotationCodec.restorePersistedProperties(on: page)
        func mismatch(_ description: String) -> PDFPageEditError {
            .annotationMismatch("Page \(pageIndex + 1): \(description)")
        }
        let annotations = page.annotations
        var consumed = Set<Int>()
        var names = Set<String>()
        var appearances: [Int: String] = [:]
        var mutated = false
        var next = 0
        for entry in entries {
            // PDFKit synthesizes and removes unnamed companion popups when writing Text annotations.
            if entry.name == nil, entry.type == "Popup" { continue }
            while next < annotations.count, consumed.contains(next)
                    || (entry.type != "Popup" && annotations[next].type == "Popup" && Self.name(of: annotations[next]) == nil) {
                next += 1
            }
            func matches(_ index: Int) -> Bool {
                !consumed.contains(index) && annotations[index].type == entry.type
                    && Self.sameBounds(annotations[index].bounds, entry.bounds)
            }
            let candidate = next < annotations.count && matches(next) ? next : annotations.indices.first(where: matches)
            guard let index = candidate else {
                throw mismatch("a \(entry.type ?? "PDF") annotation is missing or changed bounds.")
            }
            consumed.insert(index)
            let actual = annotations[index]
            if let appearance = entry.fractionalAppearance {
                // The structural stage rounds a fractional FreeText size. The second write
                // preserves a PDF string when its first character is not a slash.
                let value = appearance.hasPrefix("/") ? " " + appearance : appearance
                if restoringIDs {
                    appearances[index] = value
                } else {
                    let saved = actual.value(forAnnotationKey: .defaultAppearance) as? String
                    guard saved?.trimmingCharacters(in: .whitespacesAndNewlines)
                            == appearance.trimmingCharacters(in: .whitespacesAndNewlines) else {
                        throw mismatch("the FreeText default appearance changed.")
                    }
                }
            }
            guard let id = entry.name else { continue }
            guard names.insert(id).inserted else { throw mismatch("annotation ID \(id) is duplicated.") }
            if restoringIDs, Self.name(of: actual) == nil {
                guard actual.setValue(id, forAnnotationKey: .name) else { throw mismatch("could not restore annotation ID \(id).") }
                mutated = true
            }
            guard Self.name(of: actual) == id, actual.contents == entry.contents else {
                throw mismatch("annotation \(id) changed its ID or text.")
            }
        }
        guard let first = appearances.keys.min() else { return mutated }
        // Editing /DA on an attached FreeText makes PDFKit regenerate its font stream during
        // the second write, omitting the mandatory /Length. Setting it while detached keeps
        // the stage's appearance stream. PDFPage can only append, so retain and restore the
        // suffix in Z-order. PDFKit carries a linked popup with its parent.
        let linkedPopups = Set(annotations.compactMap { $0.popup.map(ObjectIdentifier.init) })
        let suffix = annotations[first...].filter { item in
            item.type != "Popup" || (!linkedPopups.contains(ObjectIdentifier(item))
                && item.value(forAnnotationKey: .parent) as? PDFAnnotation == nil)
        }
        for item in suffix { page.removeAnnotation(item) }
        defer { for item in suffix { page.addAnnotation(item) } }
        for (index, appearance) in appearances {
            guard annotations[index].setValue(appearance, forAnnotationKey: .defaultAppearance) else {
                throw mismatch("could not restore the FreeText default appearance.")
            }
            mutated = true
        }
        return mutated
    }

    private static func name(of annotation: PDFAnnotation) -> String? {
        guard let id = annotation.value(forAnnotationKey: .name) as? String, !id.isEmpty else { return nil }
        return id
    }

    private static func sameBounds(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.origin.x - b.origin.x) <= 0.01 && abs(a.origin.y - b.origin.y) <= 0.01
            && abs(a.width - b.width) <= 0.01 && abs(a.height - b.height) <= 0.01
    }
}
