import CoreGraphics
import PDFKit

/// Lightweight CoreGraphics inspection helpers that avoid materializing PDFKit's
/// Objective-C PDFPage wrappers and caches for untouched or annotation-free pages.
public enum CGPDFInspection {
    public struct PageMetrics: Sendable, Equatable {
        public let rotation: Int
        public let mediaBox: CGRect
        public let cropBox: CGRect
        public let hasAnnotations: Bool
    }

    public static func hasAnnotations(in page: CGPDFPage) -> Bool {
        guard let dictionary = page.dictionary else { return false }
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &array), let array else { return false }
        return CGPDFArrayGetCount(array) > 0
    }

    public static func hasAnnotations(in document: PDFDocument, at index: Int) -> Bool {
        guard let cgDoc = document.documentRef, index >= 0, index < cgDoc.numberOfPages,
              let cgPage = cgDoc.page(at: index + 1) else {
            return true
        }
        return hasAnnotations(in: cgPage)
    }

    public static func pageMetrics(in document: PDFDocument, at index: Int) -> PageMetrics? {
        guard let cgDoc = document.documentRef, index >= 0, index < cgDoc.numberOfPages,
              let cgPage = cgDoc.page(at: index + 1) else {
            return nil
        }
        let rotation = ((Int(cgPage.rotationAngle) % 360) + 360) % 360
        let media = cgPage.getBoxRect(.mediaBox)
        let crop = cgPage.getBoxRect(.cropBox)
        return PageMetrics(rotation: rotation, mediaBox: media, cropBox: crop, hasAnnotations: hasAnnotations(in: cgPage))
    }
}
