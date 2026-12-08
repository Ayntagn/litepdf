import AppKit
import PDFKit
import ReaderCore

public enum PDFAnnotationCodec {
    public enum CodecError: LocalizedError {
        case missingAnnotation(String)
        case duplicateID(String)
        case emptyID
        case invalidStackIndex(Int)
        public var errorDescription: String? {
            switch self {
            case .missingAnnotation(let id): "The annotation with ID \(id) is missing."
            case .duplicateID(let id): "The page already contains an annotation with ID \(id)."
            case .emptyID: "An annotation ID cannot be empty."
            case .invalidStackIndex(let index): "Annotation position \(index) is outside the page’s annotation list."
            }
        }
    }

    public static func kind(of annotation: PDFAnnotation) -> AnnotationKind? {
        switch annotation.type {
        case "Highlight": .highlight
        case "Underline": .underline
        case "StrikeOut": .strikeOut
        case "Text": .stickyNote
        case "FreeText": .freeText
        case "Square": .rectangle
        case "Circle": .ellipse
        case "Line": annotation.endLineStyle == .closedArrow || annotation.endLineStyle == .openArrow ? .arrow : .line
        case "Ink": .ink
        default: nil
        }
    }

    public static func read(from page: PDFPage, pageID: PageID) -> [AnnotationRecord] {
        restorePersistedProperties(on: page)
        let annotations = page.annotations
        var popupText: [ObjectIdentifier: String] = [:]
        for popup in annotations where popup.type == "Popup" {
            if let parent = popup.value(forAnnotationKey: .parent) as? PDFAnnotation {
                popupText[ObjectIdentifier(parent)] = popup.contents
            }
        }
        return annotations.compactMap { annotation in
            guard let kind = kind(of: annotation) else { return nil }
            let id: String
            if let name = annotation.value(forAnnotationKey: .name) as? String, !name.isEmpty {
                id = name
            } else {
                id = UUID().uuidString
                annotation.setValue(id, forAnnotationKey: .name)
            }
            let color = annotation.color.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let parentContents = annotation.contents ?? ""
            let contents = parentContents.isEmpty
                ? annotation.popup?.contents ?? popupText[ObjectIdentifier(annotation)] ?? ""
                : parentContents
            var record = AnnotationRecord(
                id: id, pageID: pageID, kind: kind, bounds: annotation.bounds,
                color: RGBAColor(
                    red: color.redComponent, green: color.greenComponent,
                    blue: color.blueComponent, alpha: color.alphaComponent
                ),
                contents: contents, lineWidth: annotation.border?.lineWidth ?? 1,
                modificationDate: annotation.modificationDate
            )
            switch kind {
            case .highlight, .underline, .strikeOut:
                if let points = annotation.quadrilateralPoints?.map(\.pointValue) {
                    record.quadPoints = stride(from: 0, to: points.count - 3, by: 4).map {
                        Array(points[$0..<($0 + 4)])
                    }
                }
            case .line, .arrow:
                record.linePoints = (annotation.startPoint, annotation.endPoint)
            case .ink:
                record.inkPaths = annotation.paths?.flatMap { flattenedPolylines(from: $0) }
            case .freeText:
                record.fontSize = annotation.font?.pointSize
            default:
                break
            }
            return record
        }
    }

    public static func nativeAnnotation(id: String, on page: PDFPage) -> PDFAnnotation? {
        page.annotations.first { $0.value(forAnnotationKey: .name) as? String == id && kind(of: $0) != nil }
    }

    public static func make(_ record: AnnotationRecord) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: record.bounds, forType: subtype(for: record.kind), withProperties: nil)
        annotation.shouldPrint = true
        annotation.shouldDisplay = true
        if record.kind == .stickyNote { annotation.iconType = .note }
        if record.kind == .freeText {
            annotation.alignment = .left
            annotation.fontColor = .black
        }
        apply(record, to: annotation)
        return annotation
    }

    /// PDFKit appends annotations. Retain the suffix so insertion preserves hit testing and drawing order,
    /// including the order of links, widgets and other noneditable annotations.
    public static func add(_ record: AnnotationRecord, to page: PDFPage, at index: Int? = nil) throws {
        restorePersistedProperties(on: page)
        guard !record.id.isEmpty else { throw CodecError.emptyID }
        guard !page.annotations.contains(where: { $0.value(forAnnotationKey: .name) as? String == record.id })
        else { throw CodecError.duplicateID(record.id) }
        let ordered = page.annotations.filter { $0.type != "Popup" }
        let position = index ?? ordered.count
        guard (0...ordered.count).contains(position) else { throw CodecError.invalidStackIndex(position) }
        let suffix = ordered[position...]
        for item in suffix { page.removeAnnotation(item) }
        page.addAnnotation(make(record))
        // Removing and readding a parent automatically carries its linked popup.
        for item in suffix { page.addAnnotation(item) }
    }

    public static func update(_ record: AnnotationRecord, on page: PDFPage) throws {
        restorePersistedProperties(on: page)
        guard let annotation = nativeAnnotation(id: record.id, on: page), let oldKind = kind(of: annotation)
        else { throw CodecError.missingAnnotation(record.id) }
        if subtype(for: oldKind) == subtype(for: record.kind) {
            apply(record, to: annotation)
        } else {
            let index = page.annotations.filter { $0.type != "Popup" }.firstIndex { $0 === annotation }
            try remove(id: record.id, from: page)
            try add(record, to: page, at: index)
        }
    }

    public static func remove(id: String, from page: PDFPage) throws {
        restorePersistedProperties(on: page)
        guard let annotation = nativeAnnotation(id: id, on: page) else { throw CodecError.missingAnnotation(id) }
        let popup = annotation.popup
        for companion in page.annotations where companion.type == "Popup" {
            if companion === popup || companion.value(forAnnotationKey: .parent) as? PDFAnnotation === annotation {
                page.removeAnnotation(companion)
            }
        }
        page.removeAnnotation(annotation)
    }

    /// PDFAnnotationUtilities.h specifies Z-order, relative to the union's origin.
    public static func localQuadPoints(for lineBounds: [CGRect], relativeTo bounds: CGRect) -> [[CGPoint]] {
        lineBounds.map { line in
            let local = line.offsetBy(dx: -bounds.origin.x, dy: -bounds.origin.y)
            return [
                CGPoint(x: local.minX, y: local.maxY), CGPoint(x: local.maxX, y: local.maxY),
                CGPoint(x: local.minX, y: local.minY), CGPoint(x: local.maxX, y: local.minY)
            ]
        }
    }

    /// PDF ink lists store linear strokes. Each move in a compound path starts its own stroke.
    public static func flattenedPolylines(from path: NSBezierPath) -> [[CGPoint]] {
        let copy = NSBezierPath()
        copy.append(path)
        copy.flatness = 0.25
        let flat = copy.flattened
        var strokes: [[CGPoint]] = []
        var stroke: [CGPoint] = []
        var points = Array(repeating: CGPoint.zero, count: 3)
        for index in 0..<flat.elementCount {
            switch flat.element(at: index, associatedPoints: &points) {
            case .moveTo:
                if !stroke.isEmpty { strokes.append(stroke) }
                stroke = [points[0]]
            case .lineTo:
                stroke.append(points[0])
            case .closePath:
                if let first = stroke.first, first != stroke.last { stroke.append(first) }
            default:
                break
            }
        }
        if !stroke.isEmpty { strokes.append(stroke) }
        return strokes
    }

    private static func subtype(for kind: AnnotationKind) -> PDFAnnotationSubtype {
        switch kind {
        case .highlight: .highlight
        case .underline: .underline
        case .strikeOut: .strikeOut
        case .stickyNote: .text
        case .freeText: .freeText
        case .rectangle: .square
        case .ellipse: .circle
        case .line, .arrow: .line
        case .ink: .ink
        }
    }

    private static func apply(_ record: AnnotationRecord, to annotation: PDFAnnotation) {
        annotation.bounds = record.bounds
        annotation.color = NSColor(
            srgbRed: record.color.red, green: record.color.green, blue: record.color.blue, alpha: record.color.alpha
        )
        let text: String? = record.contents.isEmpty ? nil : record.contents
        annotation.contents = text
        if let popup = annotation.popup, popup.contents != nil { popup.contents = text }
        switch record.kind {
        case .highlight, .underline, .strikeOut:
            let quads = record.quadPoints ?? localQuadPoints(for: [record.bounds], relativeTo: record.bounds)
            annotation.quadrilateralPoints = quads.flatMap { $0.map(NSValue.init(point:)) }
        case .freeText:
            let size = record.fontSize ?? 12
            if annotation.font?.pointSize != size {
                setFontSize(size, on: annotation)
            }
        case .line, .arrow:
            let points = record.linePoints ?? (.zero, CGPoint(x: record.bounds.width, y: record.bounds.height))
            annotation.startPoint = points.0
            annotation.endPoint = points.1
            annotation.endLineStyle = record.kind == .arrow ? .closedArrow : .none
        case .ink:
            annotation.paths?.forEach { annotation.remove($0) }
            for stroke in record.inkPaths ?? [] {
                guard let first = stroke.first else { continue }
                let path = NSBezierPath()
                path.move(to: first)
                for point in stroke.dropFirst() { path.line(to: point) }
                annotation.add(path)
            }
        default:
            break
        }
        switch record.kind {
        case .rectangle, .ellipse, .line, .arrow, .ink:
            let border = annotation.border ?? PDFBorder()
            border.lineWidth = record.lineWidth
            annotation.border = border
        default:
            break
        }
        annotation.modificationDate = record.modificationDate
        annotation.setValue(record.id, forAnnotationKey: .name)
    }

    // PDFKit rounds the Tf operand when assigning an NSFont. Edit the numeric token in
    // the default appearance directly to retain the document's font resource and color.
    private static func setFontSize(_ size: CGFloat, on annotation: PDFAnnotation) {
        var appearance = annotation.value(forAnnotationKey: .defaultAppearance) as? String ?? ""
        if fontSizeOperand(in: appearance) == nil {
            let name = annotation.font?.fontName ?? "Helvetica"
            annotation.font = NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size)
            appearance = annotation.value(forAnnotationKey: .defaultAppearance) as? String ?? ""
        }
        if let operand = fontSizeOperand(in: appearance) {
            let number = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(size))
            appearance.replaceSubrange(operand.startIndex..<operand.endIndex, with: number)
            annotation.setValue(appearance, forAnnotationKey: .defaultAppearance)
        }
    }

    private static func fontSizeOperand(in appearance: String) -> Substring? {
        let tokens = appearance.split(whereSeparator: \.isWhitespace)
        guard let tf = tokens.lastIndex(of: "Tf"), tf > 0, Double(tokens[tf - 1]) != nil else { return nil }
        return tokens[tf - 1]
    }

    static func fractionalAppearance(_ appearance: String?) -> String? {
        guard let appearance, let operand = fontSizeOperand(in: appearance), let size = Double(operand),
              size.isFinite, size != size.rounded() else { return nil }
        return appearance
    }
}

extension PDFAnnotationCodec {
    /// On first load, recover the file's actual sticky-note rectangle and opacity. PDFKit
    /// substitutes a 24 pt icon rectangle and omits alpha from its color accessor on reopen.
    /// Doing this once also prevents a later read from overriding an in-memory color or move.
    public static func restorePersistedProperties(on page: PDFPage) {
        let key = Unmanaged.passUnretained(PreparedPage.self as AnyObject).toOpaque()
        guard objc_getAssociatedObject(page, key) == nil else { return }
        objc_setAssociatedObject(page, key, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard let pageDictionary = page.pageRef?.dictionary else { return }
        var entries: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(pageDictionary, "Annots", &entries), let entries else { return }

        // PDFKit may add companion popups. Match by subtype and upper-left corner,
        // retaining stacking order for otherwise identical annotations.
        var byPosition: [AnnotationPosition: [PDFAnnotation]] = [:]
        for native in page.annotations.reversed() {
            guard let type = native.type else { continue }
            byPosition[AnnotationPosition(type, native.bounds), default: []].append(native)
        }
        var originals: [CGPDFDictionaryRef: PDFAnnotation] = [:]
        var popupRefs: [(parent: PDFAnnotation, popup: CGPDFDictionaryRef)] = []
        var parentRefs: [(popup: PDFAnnotation, parent: CGPDFDictionaryRef)] = []
        var popupsByRect: [AnnotationPosition: [PDFAnnotation]] = [:]
        for index in 0..<CGPDFArrayGetCount(entries) {
            var dictionary: CGPDFDictionaryRef?
            var name: UnsafePointer<CChar>?
            guard CGPDFArrayGetDictionary(entries, index, &dictionary), let dictionary,
                  CGPDFDictionaryGetName(dictionary, "Subtype", &name), let name,
                  let rect = storedRect(in: dictionary) else { continue }
            let position = AnnotationPosition(String(cString: name), rect)
            guard let native = byPosition[position]?.popLast() else { continue }
            originals[dictionary] = native
            var companion: CGPDFDictionaryRef?
            if native.type == "Popup" {
                popupsByRect[position, default: []].append(native)
                if CGPDFDictionaryGetDictionary(dictionary, "Parent", &companion), let companion {
                    parentRefs.append((native, companion))
                }
            } else if CGPDFDictionaryGetDictionary(dictionary, "Popup", &companion), let companion {
                popupRefs.append((native, companion))
            }
            guard kind(of: native) != nil else { continue }
            if native.type == "FreeText" {
                // The convenience accessor on a newly opened PDF rounds even a correctly
                // stored fractional font. Rebind the typed /DA from the page dictionary.
                var value: CGPDFStringRef?
                if CGPDFDictionaryGetString(dictionary, "DA", &value), let value,
                   let appearance = fractionalAppearance(CGPDFStringCopyTextString(value) as String?) {
                    native.setValue(appearance, forAnnotationKey: .defaultAppearance)
                }
            }
            if native.type == "Text", native.bounds != rect, native.bounds.size == CGSize(width: 24, height: 24) {
                native.bounds = rect
            }
            if native.color.alphaComponent == 1, let opacity = storedOpacity(in: dictionary), opacity < 1 {
                native.color = native.color.withAlphaComponent(opacity)
            }
        }
        // On some PDFs PDFKit constructs a new popup wrapper for the parent while exposing the
        // real file entry separately on the page. Reunite them before editing or reading comments.
        var linked = Set<ObjectIdentifier>()
        for (parent, ref) in popupRefs {
            let match = originals[ref] ?? storedRect(in: ref).flatMap { rect in
                popupsByRect[AnnotationPosition("Popup", rect)]?.first { !linked.contains(ObjectIdentifier($0)) }
            }
            if let popup = match, linked.insert(ObjectIdentifier(popup)).inserted, parent.popup !== popup {
                parent.popup = popup
            }
        }
        for (popup, ref) in parentRefs where !linked.contains(ObjectIdentifier(popup)) {
            if let parent = originals[ref], parent.popup !== popup { parent.popup = popup }
        }
        // Migrate legacy LitePDF markups whose /Contents merely mirrored the quoted page text,
        // which caused macOS PDFKit to draw floating yellow comment bubbles over adjacent text.
        for native in page.annotations {
            guard let k = kind(of: native), [.highlight, .underline, .strikeOut].contains(k),
                  let rawContents = native.contents, !rawContents.isEmpty else { continue }
            let quads: [[CGPoint]]? = native.quadrilateralPoints.map { pts in
                let cg = pts.map(\.pointValue)
                return stride(from: 0, to: max(0, cg.count - 3), by: 4).map { Array(cg[$0..<($0 + 4)]) }
            }
            let excerpt = MarkupExcerpt.text(quadPoints: quads, bounds: native.bounds, on: page)
            if !excerpt.isEmpty,
               MarkupExcerpt.normalizedForComparison(rawContents) == MarkupExcerpt.normalizedForComparison(excerpt) {
                native.contents = nil
            }
        }
    }

    private final class PreparedPage: NSObject {}

    private struct AnnotationPosition: Hashable {
        let type: String
        let x: CGFloat
        let top: CGFloat
        let width: CGFloat?
        let height: CGFloat?
        init(_ type: String, _ rect: CGRect) {
            self.type = type
            x = rect.minX
            top = rect.maxY
            width = type == "Text" ? nil : rect.width
            height = type == "Text" ? nil : rect.height
        }
    }

    private static func storedRect(in dictionary: CGPDFDictionaryRef) -> CGRect? {
        var rect: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Rect", &rect), let rect, CGPDFArrayGetCount(rect) == 4 else { return nil }
        var x1: CGFloat = 0, y1: CGFloat = 0, x2: CGFloat = 0, y2: CGFloat = 0
        guard CGPDFArrayGetNumber(rect, 0, &x1), CGPDFArrayGetNumber(rect, 1, &y1),
              CGPDFArrayGetNumber(rect, 2, &x2), CGPDFArrayGetNumber(rect, 3, &y2) else { return nil }
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1).standardized
    }

    private static func storedOpacity(in dictionary: CGPDFDictionaryRef) -> CGFloat? {
        var alpha: CGFloat = 1
        if CGPDFDictionaryGetNumber(dictionary, "CA", &alpha), (0...1).contains(alpha) { return alpha }

        // Quartz encodes NSColor alpha in the normal appearance's stroke/fill graphics states.
        // Only infer a single opacity when the appearance agrees on that value.
        var ap: CGPDFDictionaryRef?, stream: CGPDFStreamRef?, resources: CGPDFDictionaryRef?, states: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "AP", &ap), let ap,
              CGPDFDictionaryGetStream(ap, "N", &stream), let stream, let form = CGPDFStreamGetDictionary(stream),
              CGPDFDictionaryGetDictionary(form, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "ExtGState", &states), let states else { return nil }
        var values = Set<CGFloat>()
        CGPDFDictionaryApplyBlock(states, { _, value, _ in
            var state: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(value, .dictionary, &state), let state {
                for channel in ["CA", "ca"] {
                    var opacity: CGFloat = 1
                    if CGPDFDictionaryGetNumber(state, channel, &opacity), (0...1).contains(opacity) { values.insert(opacity) }
                }
            }
            return values.count < 2
        }, nil)
        return values.count == 1 ? values.first : nil
    }
}
