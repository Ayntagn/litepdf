import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import ReaderCore
import Testing
import ThumbnailPipeline
import UniformTypeIdentifiers

@Suite struct HybridPipelineTests {
    private func makeScannedJPEGPDF(pages: Int, rotation: Int = 0) throws -> Data {
        // Generate a crisp 512x512 JPEG with blue top-left and green bottom-right quadrants.
        let w = 512, h = 512
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmap = try #require(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        bitmap.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: h / 2, width: w / 2, height: h / 2))
        bitmap.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h / 2))
        let cgImg = try #require(bitmap.makeImage())
        let jpegData = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(jpegData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImg, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        try #require(CGImageDestinationFinalize(dest))
        let jpegSource = try #require(CGImageSourceCreateWithData(jpegData, nil))
        let jpegImage = try #require(CGImageSourceCreateImageAtIndex(jpegSource, 0, nil))

        let pdfData = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: pdfData))
        var box = CGRect(x: 0, y: 0, width: 400, height: 400)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<pages {
            ctx.beginPDFPage(nil)
            ctx.draw(jpegImage, in: box)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        if rotation != 0 {
            let doc = try #require(PDFDocument(data: pdfData as Data))
            for i in 0..<doc.pageCount { doc.page(at: i)?.rotation = rotation }
            return try #require(doc.dataRepresentation())
        }
        return pdfData as Data
    }

    @Test func scannedJPEGHybridRenderMatchesQuadrantPixelsAndSupportsConcurrency() async throws {
        let data = try makeScannedJPEGPDF(pages: 12)
        let worker = ThumbnailWorker(data: data, revision: 1, concurrency: 4)
        let ids = (0..<12).map { _ in PageID() }
        let requests = ids.enumerated().map { idx, id in
            ThumbnailRequest(
                key: ThumbnailKey(revision: 1, pageID: id, rotation: 0, pixelWidth: 80, pixelHeight: 80),
                pageIndex: idx
            )
        }
        let images = try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for (idx, req) in requests.enumerated() {
                group.addTask { (idx, try await worker.image(for: req)) }
            }
            var result = [Int: CGImage]()
            for try await (idx, img) in group { result[idx] = img }
            return result
        }
        #expect(images.count == 12)
        let first = try #require(images[0])
        let raw = try #require(first.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(raw))
        // Top-left (x=15, row=15) is blue; bottom-right (x=65, row=65) is green.
        let tl = 15 * first.bytesPerRow + 15 * 4
        #expect(ptr[tl + 2] > 200 && ptr[tl] < 40)
        let br = 65 * first.bytesPerRow + 65 * 4
        #expect(ptr[br + 1] > 200 && ptr[br] < 40)
    }

    @Test func surgicalInvalidationAndMemoryPressureTrimCacheSelectively() async throws {
        let data = try makeScannedJPEGPDF(pages: 4)
        let worker = ThumbnailWorker(data: data, revision: 2, byteLimit: 4 * 1024 * 1024)
        let ids = (0..<4).map { _ in PageID() }
        for (i, id) in ids.enumerated() {
            let req = ThumbnailRequest(
                key: ThumbnailKey(revision: 2, pageID: id, rotation: 0, pixelWidth: 64, pixelHeight: 64),
                pageIndex: i
            )
            _ = try await worker.image(for: req)
        }
        let before = await worker.statistics()
        #expect(before.cache.count == 4)

        await worker.invalidate(pageIDs: [ids[1]])
        let afterInvalidate = await worker.statistics()
        #expect(afterInvalidate.cache.count == 3)

        MemoryPressureMonitor.shared.simulate(.critical)
        let afterPressure = await worker.statistics()
        #expect(afterPressure.cache.count == 0 && afterPressure.cache.bytes == 0)
    }
}
