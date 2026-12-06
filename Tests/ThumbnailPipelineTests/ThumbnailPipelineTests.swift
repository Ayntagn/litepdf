import CoreGraphics
import Foundation
import PDFKit
import ReaderCore
import Testing
import ThumbnailPipeline

@Test func leastRecentlyUsedEvictionAndAccounting() {
    let cache = ByteCostedLRUCache<Int, String>(byteLimit: 10)
    cache.insert("A", for: 1, cost: 4)
    cache.insert("B", for: 2, cost: 5)
    #expect(cache.value(for: 1) == "A")
    cache.insert("C", for: 3, cost: 6)
    #expect(cache.statistics.bytes == 10)
    #expect(cache.value(for: 2) == nil)
    #expect(cache.statistics.hits == 1)
    #expect(cache.statistics.misses == 1)
    cache.insert("new A", for: 1, cost: 2)
    #expect(cache.statistics.bytes == 8)
    cache.insert("oversized", for: 3, cost: 11)
    #expect(cache.statistics.count == 1)
    #expect(cache.statistics.bytes == 2)
    #expect(cache.value(for: 1) == "new A")
    let disabled = ByteCostedLRUCache<String, Int>(byteLimit: 0)
    disabled.insert(1, for: "one", cost: 1)
    #expect(disabled.statistics.bytes == 0)
}

private func fixture(pages: Int) throws -> Data {
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data))
    var media = CGRect(x: 0, y: 0, width: 140, height: 100)
    let context = try #require(CGContext(consumer: consumer, mediaBox: &media, nil))
    for _ in 0..<pages {
        context.beginPDFPage(nil)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 30, y: 25, width: 20, height: 15))
        context.endPDFPage()
    }
    context.closePDF()
    let document = try #require(PDFDocument(data: data as Data))
    let page = try #require(document.page(at: 0))
    page.setBounds(CGRect(x: 20, y: 10, width: 100, height: 60), for: .cropBox)
    page.rotation = 90
    return try #require(document.dataRepresentation())
}

private func request(_ pageIndex: Int, id: PageID = PageID()) -> ThumbnailRequest {
    ThumbnailRequest(key: ThumbnailKey(revision: 3, pageID: id, rotation: pageIndex == 0 ? 90 : 0,
                                       pixelWidth: 60, pixelHeight: 100), pageIndex: pageIndex)
}

@Test func decoderRecyclingCropRotationAndCacheHits() async throws {
    let data = try fixture(pages: 17)
    let worker = ThumbnailWorker(data: data, revision: 3)
    let requests = (0..<17).map { request($0) }
    let image = try await worker.image(for: requests[0])
    #expect(image.width == 60 && image.height == 100)
    let bytes = try #require(image.dataProvider?.data)
    let pixels = try #require(CFDataGetBytePtr(bytes))
    // The red 20 x 15 rectangle lies at (10, 15) in unrotated crop coordinates.
    // A clockwise quarter turn puts it at x=15..30, row=10..30 from the top.
    func isRed(x: Int, row: Int) -> Bool {
        let p = row * image.bytesPerRow + x * 4
        return pixels[p] > 240 && pixels[p + 1] < 20 && pixels[p + 2] < 20
    }
    #expect(isRed(x: 22, row: 20))
    #expect(!isRed(x: 10, row: 20))
    #expect(!isRed(x: 22, row: 70))
    _ = try await worker.image(for: requests[0])
    for item in requests.dropFirst() { _ = try await worker.image(for: item) }
    let stats = await worker.statistics()
    #expect(stats.renders == 17)
    #expect(stats.decoderOpens == 3)
    #expect(stats.cache.hits == 1)
    #expect(stats.cache.misses == 17)
}

@Test func scrollingCancelsQueuedWorkAndTaskCancellationWakesWaiters() async throws {
    let data = try fixture(pages: 3)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let worker = ThumbnailWorker(revision: 3) {
        entered.signal()
        release.wait()
        guard let document = PDFDocument(data: data) else { throw ThumbnailError.unreadableDocument }
        return document
    }
    let first = request(0), second = request(1), third = request(2)
    await worker.prefetch([first, second])
    // Wait outside the cooperative executor while a worker owns the decoder.
    let opened = await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success) }
    }
    #expect(opened)
    defer { release.signal() }
    let pending = Task { try await worker.image(for: first) }
    pending.cancel()
    await #expect(throws: CancellationError.self) { try await pending.value }
    await worker.prefetch([third])
    release.signal()
    _ = try await worker.image(for: third)
    let stats = await worker.statistics()
    #expect(stats.renders == 1)
    #expect(stats.cache.count == 1)
}

@Test func rejectsStaleRevisionsAndInvalidIndices() async throws {
    let worker = try ThumbnailWorker(data: fixture(pages: 1), revision: 3)
    let stale = ThumbnailRequest(key: ThumbnailKey(revision: 4, pageID: PageID(), rotation: 0,
                                                  pixelWidth: 30, pixelHeight: 20), pageIndex: 0)
    await #expect(throws: ThumbnailError.staleRevision) { try await worker.image(for: stale) }
    await #expect(throws: ThumbnailError.invalidPage) { try await worker.image(for: request(10)) }
}
