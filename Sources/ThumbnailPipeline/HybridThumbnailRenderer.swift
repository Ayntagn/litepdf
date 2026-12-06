import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import PDFKitEngine
import ReaderCore

/// Three-tier thumbnail rendering slot owned by a single actor:
/// 1. Single-JPEG scanned pages: DCT-domain subsampled decode via ImageIO (~10x faster, ~75% less RAM).
/// 2. Annotation-free vector/text pages: direct CoreGraphics CGPDFPage draw (avoids PDFPage cache bloat).
/// 3. Annotated pages: full PDFKit PDFPage.draw fallback for 100% annotation appearance fidelity.
actor HybridThumbnailSlot {
    private let data: Data
    private let password: String?
    private let recycleEvery: Int
    private var cgDocument: CGPDFDocument?
    private var pdfDocument: PDFDocument?
    private(set) var opens = 0
    private(set) var renders = 0
    private(set) var jpegFastPathHits = 0
    private(set) var cgFastPathHits = 0
    private var rendersSinceOpen = 0

    init(data: Data, password: String?, recycleEvery: Int = 8) {
        self.data = data
        self.password = password
        self.recycleEvery = max(1, recycleEvery)
    }

    func releaseDecoders() {
        cgDocument = nil
        pdfDocument = nil
        rendersSinceOpen = 0
    }

    func render(_ request: ThumbnailRequest) throws -> CGImage {
        try Task.checkCancellation()
        return try autoreleasepool {
            let cgDoc = try openCGDocument()
            let key = request.key
            guard request.pageIndex >= 0, request.pageIndex < cgDoc.numberOfPages,
                  let cgPage = cgDoc.page(at: request.pageIndex + 1) else {
                throw ThumbnailError.invalidPage
            }
            let rotation = ((Int(cgPage.rotationAngle) % 360) + 360) % 360
            guard rotation == key.rotation else { throw ThumbnailError.invalidPage }

            let crop = cgPage.getBoxRect(.cropBox)
            let size = rotation % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
            let width = key.pixelWidth, height = key.pixelHeight
            let (stride, overflowsRow) = width.multipliedReportingOverflow(by: 4)
            guard width > 0, height > 0, !overflowsRow, !stride.multipliedReportingOverflow(by: height).overflow,
                  size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
                throw ThumbnailError.invalidDimensions
            }
            try Task.checkCancellation()

            let image: CGImage
            if !CGPDFInspection.hasAnnotations(in: cgPage) {
                if let fastJPEG = renderSingleJPEGPageIfEligible(
                    cgPage, crop: crop, rotation: rotation, displaySize: size, width: width, height: height, stride: stride
                ) {
                    jpegFastPathHits += 1
                    image = fastJPEG
                } else {
                    cgFastPathHits += 1
                    image = try renderCGPage(
                        cgPage, crop: crop, rotation: rotation, displaySize: size, width: width, height: height, stride: stride
                    )
                }
            } else {
                image = try renderAnnotatedPage(
                    request: request, displaySize: size, width: width, height: height, stride: stride
                )
            }

            renders += 1
            rendersSinceOpen += 1
            if rendersSinceOpen >= recycleEvery {
                cgDocument = nil
                pdfDocument = nil
                rendersSinceOpen = 0
            }
            return image
        }
    }

    private func openCGDocument() throws -> CGPDFDocument {
        if let cgDocument { return cgDocument }
        guard let provider = CGDataProvider(data: data as CFData),
              let doc = CGPDFDocument(provider) else {
            throw ThumbnailError.unreadableDocument
        }
        if doc.isEncrypted && !doc.isUnlocked {
            guard let password, doc.unlockWithPassword(password), doc.isUnlocked else {
                throw ThumbnailError.unreadableDocument
            }
        }
        cgDocument = doc
        opens += 1
        return doc
    }

    private func openPDFDocument() throws -> PDFDocument {
        if let pdfDocument { return pdfDocument }
        guard let doc = PDFDocument(data: data) else { throw ThumbnailError.unreadableDocument }
        if doc.isLocked {
            guard let password, doc.unlock(withPassword: password), !doc.isLocked else {
                throw ThumbnailError.unreadableDocument
            }
        }
        pdfDocument = doc
        return doc
    }

    private func makeContext(width: Int, height: Int, stride: Int) throws -> CGContext {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ThumbnailError.bitmapAllocation
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .medium
        return context
    }

    private func renderCGPage(
        _ cgPage: CGPDFPage, crop: CGRect, rotation: Int, displaySize: CGSize, width: Int, height: Int, stride: Int
    ) throws -> CGImage {
        let context = try makeContext(width: width, height: height, stride: stride)
        let box = CGRect(x: 0, y: 0, width: width, height: height)
        let scale = min(box.width / displaySize.width, box.height / displaySize.height)
        context.translateBy(x: (box.width - displaySize.width * scale) / 2,
                            y: (box.height - displaySize.height * scale) / 2)
        context.scaleBy(x: scale, y: scale)
        applyPageRotation(rotation, crop: crop, to: context)
        context.clip(to: crop)
        context.drawPDFPage(cgPage)
        guard let image = context.makeImage() else { throw ThumbnailError.bitmapAllocation }
        return image
    }

    private func renderAnnotatedPage(
        request: ThumbnailRequest, displaySize: CGSize, width: Int, height: Int, stride: Int
    ) throws -> CGImage {
        let doc = try openPDFDocument()
        guard let page = doc.page(at: request.pageIndex) else { throw ThumbnailError.invalidPage }
        let context = try makeContext(width: width, height: height, stride: stride)
        let box = CGRect(x: 0, y: 0, width: width, height: height)
        let scale = min(box.width / displaySize.width, box.height / displaySize.height)
        context.translateBy(x: (box.width - displaySize.width * scale) / 2,
                            y: (box.height - displaySize.height * scale) / 2)
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { throw ThumbnailError.bitmapAllocation }
        return image
    }

    private func applyPageRotation(_ rotation: Int, crop: CGRect, to context: CGContext) {
        switch rotation {
        case 90:
            context.translateBy(x: 0, y: crop.width)
            context.rotate(by: -.pi / 2)
        case 180:
            context.translateBy(x: crop.width, y: crop.height)
            context.rotate(by: .pi)
        case 270:
            context.translateBy(x: crop.height, y: 0)
            context.rotate(by: .pi / 2)
        default:
            break
        }
        context.translateBy(x: -crop.minX, y: -crop.minY)
    }

    /// Strict eligibility check for scanned single-JPEG pages. Any page with text, vector strokes,
    /// multiple XObjects, masks, non-standard color spaces or partial crop falls back cleanly to CGPDFPage.
    private func renderSingleJPEGPageIfEligible(
        _ cgPage: CGPDFPage, crop: CGRect, rotation: Int, displaySize: CGSize, width: Int, height: Int, stride: Int
    ) -> CGImage? {
        guard let pageDict = cgPage.dictionary else { return nil }
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(pageDict, "Resources", &resources), let resources else { return nil }
        var xObjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjects), let xObjects else { return nil }

        // Require exactly one XObject entry, and it must be a clean DCTDecode JPEG Image.
        var foundName: String?
        var foundStream: CGPDFStreamRef?
        var count = 0
        CGPDFDictionaryApplyBlock(xObjects, { key, value, _ in
            count += 1
            guard count == 1 else { return false }
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(value, .stream, &stream), let stream {
                foundName = String(cString: key)
                foundStream = stream
            }
            return true
        }, nil)
        guard count == 1, let xObjectName = foundName, let imageStream = foundStream,
              let imageDict = CGPDFStreamGetDictionary(imageStream) else { return nil }

        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(imageDict, "Subtype", &subtype), let subtype,
              String(cString: subtype) == "Image" else { return nil }

        // Reject masks, soft masks, custom Decode arrays, or image masks.
        var obj: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(imageDict, "SMask", &obj)
            || CGPDFDictionaryGetObject(imageDict, "Mask", &obj)
            || CGPDFDictionaryGetObject(imageDict, "Decode", &obj) {
            return nil
        }
        var isImageMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(imageDict, "ImageMask", &isImageMask), isImageMask != 0 { return nil }

        // Accept DeviceRGB, DeviceGray, or 1/3-channel ICCBased color spaces.
        if !Self.isSupportedJPEGColorSpace(imageDict) {
            return nil
        }

        // Verify the content stream solely draws this single XObject covering the cropBox.
        guard let imageRect = SingleJPEGStreamScanner.scan(page: cgPage, expectedXObject: xObjectName),
              abs(imageRect.minX - crop.minX) <= 1, abs(imageRect.minY - crop.minY) <= 1,
              abs(imageRect.maxX - crop.maxX) <= 1, abs(imageRect.maxY - crop.maxY) <= 1 else {
            return nil
        }

        var format: CGPDFDataFormat = .raw
        guard let rawData = CGPDFStreamCopyData(imageStream, &format), format == .jpegEncoded else {
            return nil
        }

        let box = CGRect(x: 0, y: 0, width: width, height: height)
        let scale = min(box.width / displaySize.width, box.height / displaySize.height)
        let targetMax = max(16, Int(ceil(max(displaySize.width, displaySize.height) * scale)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(rawData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = try? makeContext(width: width, height: height, stride: stride) else {
            return nil
        }
        context.translateBy(x: (box.width - displaySize.width * scale) / 2,
                            y: (box.height - displaySize.height * scale) / 2)
        context.scaleBy(x: scale, y: scale)
        applyPageRotation(rotation, crop: crop, to: context)
        context.draw(thumb, in: imageRect)
        return context.makeImage()
    }

    private static func isSupportedJPEGColorSpace(_ imageDict: CGPDFDictionaryRef) -> Bool {
        var csName: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(imageDict, "ColorSpace", &csName), let csName {
            let cs = String(cString: csName)
            return cs == "DeviceRGB" || cs == "DeviceGray"
        }
        var csArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(imageDict, "ColorSpace", &csArray), let csArray,
           CGPDFArrayGetCount(csArray) >= 2 {
            var kind: UnsafePointer<CChar>?
            var profileStream: CGPDFStreamRef?
            if CGPDFArrayGetName(csArray, 0, &kind), let kind, String(cString: kind) == "ICCBased",
               CGPDFArrayGetStream(csArray, 1, &profileStream), let profileStream,
               let profileDict = CGPDFStreamGetDictionary(profileStream) {
                var components: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(profileDict, "N", &components) {
                    return components == 1 || components == 3
                }
            }
        }
        return false
    }
}

/// Minimal PDF content-stream scanner verifying a page contains solely a single upright image Do call.
private final class SingleJPEGStreamScanner {
    var expectedName: String
    var stack: [CGAffineTransform] = [.identity]
    var ctm: CGAffineTransform = .identity
    var drawnRect: CGRect?
    var drawCount = 0
    var invalid = false

    private init(expectedName: String) { self.expectedName = expectedName }

    static func scan(page: CGPDFPage, expectedXObject: String) -> CGRect? {
        let state = SingleJPEGStreamScanner(expectedName: expectedXObject)
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        let scanner = CGPDFScannerCreate(stream, operatorTable, Unmanaged.passUnretained(state).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        guard CGPDFScannerScan(scanner), !state.invalid, state.drawCount == 1 else { return nil }
        return state.drawnRect
    }

    private nonisolated(unsafe) static let operatorTable: CGPDFOperatorTableRef = {
        let table = CGPDFOperatorTableCreate()!
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info else { return }
            let s = Unmanaged<SingleJPEGStreamScanner>.fromOpaque(info).takeUnretainedValue()
            s.stack.append(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info else { return }
            let s = Unmanaged<SingleJPEGStreamScanner>.fromOpaque(info).takeUnretainedValue()
            if s.stack.count > 1 { s.ctm = s.stack.removeLast() }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info else { return }
            let s = Unmanaged<SingleJPEGStreamScanner>.fromOpaque(info).takeUnretainedValue()
            var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0, c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
                  CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
                  CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else {
                s.invalid = true
                return
            }
            let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
            s.ctm = m.concatenating(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info else { return }
            let s = Unmanaged<SingleJPEGStreamScanner>.fromOpaque(info).takeUnretainedValue()
            var rawName: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &rawName), let rawName,
                  String(cString: rawName) == s.expectedName else {
                s.invalid = true
                return
            }
            s.drawCount += 1
            // Only accept upright non-sheared positive-scale placement.
            let m = s.ctm
            guard s.drawCount == 1, m.a > 0, m.d > 0, abs(m.b) < 1e-4, abs(m.c) < 1e-4 else {
                s.invalid = true
                return
            }
            s.drawnRect = CGRect(x: m.tx, y: m.ty, width: m.a, height: m.d)
        }
        let forbidden = ["BT", "ET", "Tj", "TJ", "'", "\"", "S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "sh", "BI"]
        for op in forbidden {
            CGPDFOperatorTableSetCallback(table, op) { _, info in
                guard let info else { return }
                Unmanaged<SingleJPEGStreamScanner>.fromOpaque(info).takeUnretainedValue().invalid = true
            }
        }
        return table
    }()
}
