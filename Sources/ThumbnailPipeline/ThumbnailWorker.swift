import CoreGraphics
import Foundation
import PDFKit
import ReaderCore

public struct ThumbnailRequest: Hashable, Sendable {
    public let key: ThumbnailKey
    public let pageIndex: Int

    public init(key: ThumbnailKey, pageIndex: Int) {
        self.key = key
        self.pageIndex = pageIndex
    }
}

public enum ThumbnailError: LocalizedError {
    case unreadableDocument, staleRevision, invalidPage, invalidDimensions, bitmapAllocation

    public var errorDescription: String? {
        switch self {
        case .unreadableDocument: "Could not open the thumbnail source."
        case .staleRevision: "The thumbnail request belongs to a different document revision."
        case .invalidPage: "The requested page or rotation is unavailable."
        case .invalidDimensions: "The thumbnail dimensions or page crop box are invalid."
        case .bitmapAllocation: "Could not allocate the thumbnail bitmap."
        }
    }
}

public struct ThumbnailStatistics: Sendable {
    public let decoderOpens: Int
    public let renders: Int
    public let cache: CacheStatistics
}

/// Legacy single-slot decoder for custom PDFDocument opener closures.
private actor CustomThumbnailDecoder {
    let open: @Sendable () throws -> PDFDocument
    private var document: PDFDocument?
    private(set) var opens = 0
    private(set) var renders = 0

    init(open: @escaping @Sendable () throws -> PDFDocument) { self.open = open }

    func release() { document = nil }

    func render(_ request: ThumbnailRequest) throws -> CGImage {
        try Task.checkCancellation()
        return try autoreleasepool {
            if document == nil {
                document = try open()
                opens += 1
            }
            let key = request.key
            guard let document, request.pageIndex >= 0, request.pageIndex < document.pageCount,
                  let page = document.page(at: request.pageIndex),
                  ((page.rotation % 360) + 360) % 360 == key.rotation else { throw ThumbnailError.invalidPage }
            try Task.checkCancellation()
            let crop = page.bounds(for: .cropBox)
            let size = key.rotation % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
            let width = key.pixelWidth, height = key.pixelHeight
            let (stride, overflowsRow) = width.multipliedReportingOverflow(by: 4)
            guard width > 0, height > 0, !overflowsRow, !stride.multipliedReportingOverflow(by: height).overflow,
                  size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
                throw ThumbnailError.invalidDimensions
            }
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw ThumbnailError.bitmapAllocation
            }
            let box = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(box)
            let scale = min(box.width / size.width, box.height / size.height)
            context.translateBy(x: (box.width - size.width * scale) / 2, y: (box.height - size.height * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: context)
            guard let image = context.makeImage() else { throw ThumbnailError.bitmapAllocation }
            renders += 1
            if renders.isMultiple(of: 8) { self.document = nil }
            return image
        }
    }
}

/// Demand requests outrank queued prefetch. Identical requests share one render.
/// Uses an idle-first bounded multi-core hybrid pool (JPEG DCT / CGPDF / PDFKit) for data-backed documents.
public actor ThumbnailWorker {
    private enum Backend {
        case custom(CustomThumbnailDecoder)
        case hybrid([HybridThumbnailSlot])

        var maxConcurrency: Int {
            switch self {
            case .custom: 1
            case .hybrid(let slots): slots.count
            }
        }
    }

    private final class Job {
        let request: ThumbnailRequest
        let sequence: UInt64
        var prefetched = false
        var running = false
        var waiters = [UUID: CheckedContinuation<CGImage, any Error>]()

        init(_ request: ThumbnailRequest, sequence: UInt64) {
            self.request = request
            self.sequence = sequence
        }
    }

    public nonisolated let revision: DocumentRevision
    private let backend: Backend
    private let cache: ByteCostedLRUCache<ThumbnailKey, CGImage>
    private var jobs = [ThumbnailKey: Job]()
    private var nextSequence: UInt64 = 0
    private var busySlots = Set<Int>()
    private var activeRenders = [ThumbnailKey: Task<CGImage, any Error>]()
    private var pressureObserverID: UUID?

    public static var defaultConcurrency: Int {
        min(max(2, ProcessInfo.processInfo.activeProcessorCount / 2), 4)
    }

    public init(revision: DocumentRevision, byteLimit: Int = 16 * 1024 * 1024,
                openDocument: @escaping @Sendable () throws -> PDFDocument) {
        self.revision = revision
        self.backend = .custom(CustomThumbnailDecoder(open: openDocument))
        let cache = ByteCostedLRUCache<ThumbnailKey, CGImage>(byteLimit: byteLimit)
        self.cache = cache
        self.pressureObserverID = MemoryPressureMonitor.shared.addObserver { [weak cache] level in
            guard let cache else { return }
            switch level {
            case .critical: cache.removeAll()
            case .warning: cache.trim(toBytes: cache.byteLimit / 4)
            case .normal: break
            }
        }
    }

    public init(data: Data, revision: DocumentRevision, byteLimit: Int = 16 * 1024 * 1024,
                password: String? = nil, concurrency: Int? = nil) {
        self.revision = revision
        let count = max(1, min(concurrency ?? Self.defaultConcurrency, 6))
        let slots = (0..<count).map { _ in HybridThumbnailSlot(data: data, password: password) }
        self.backend = .hybrid(slots)
        let cache = ByteCostedLRUCache<ThumbnailKey, CGImage>(byteLimit: byteLimit)
        self.cache = cache
        self.pressureObserverID = MemoryPressureMonitor.shared.addObserver { [weak cache] level in
            guard let cache else { return }
            switch level {
            case .critical: cache.removeAll()
            case .warning: cache.trim(toBytes: cache.byteLimit / 4)
            case .normal: break
            }
        }
    }

    /// Map the source once so that a later atomic Save keeps serving this revision's bytes.
    public init(url: URL, revision: DocumentRevision, byteLimit: Int = 16 * 1024 * 1024,
                password: String? = nil, concurrency: Int? = nil) throws {
        let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
        self.init(data: mapped, revision: revision, byteLimit: byteLimit, password: password, concurrency: concurrency)
    }

    deinit {
        if let id = pressureObserverID {
            MemoryPressureMonitor.shared.removeObserver(id)
        }
    }

    public func image(for request: ThumbnailRequest) async throws -> CGImage {
        try Task.checkCancellation()
        guard request.key.revision == revision else { throw ThumbnailError.staleRevision }
        if let cached = cache.value(for: request.key) { return cached }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let job = enqueue(request)
                job.waiters[id] = continuation
                schedule()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, for: request.key) }
        }
    }

    /// Replace the visible + adjacent range. Drop obsolete work immediately.
    public func prefetch(_ requests: [ThumbnailRequest]) {
        let keep = Set(requests.map(\.key))
        for key in Array(jobs.keys) where !keep.contains(key) { cancelJob(key) }
        for request in requests where request.key.revision == revision && !cache.contains(request.key) {
            enqueue(request).prefetched = true
        }
        schedule()
    }

    public func cancelAll() {
        for key in Array(jobs.keys) { cancelJob(key) }
    }

    public func trimCache(toBytes limit: Int) {
        cache.trim(toBytes: limit)
    }

    public func releaseIdleDecoders() async {
        switch backend {
        case .custom(let decoder):
            if busySlots.isEmpty { await decoder.release() }
        case .hybrid(let slots):
            for (index, slot) in slots.enumerated() where !busySlots.contains(index) {
                await slot.releaseDecoders()
            }
        }
    }

    /// Surgically evict cached thumbnails for specific edited pages without wiping the entire cache.
    public func invalidate(pageIDs: Set<PageID>) {
        guard !pageIDs.isEmpty else { return }
        cache.remove { pageIDs.contains($0.pageID) }
        for (key, _) in jobs where pageIDs.contains(key.pageID) {
            cancelJob(key)
        }
    }

    /// Store a freshly rendered single-page thumbnail directly into cache (used after in-memory edits).
    public func store(_ image: CGImage, for key: ThumbnailKey) {
        guard key.revision == revision else { return }
        cache.insert(image, for: key, cost: image.bytesPerRow * image.height)
    }

    /// Fast single-page live render for an in-memory edited page without serializing the whole PDF.
    public static func renderLivePage(_ page: PDFPage, pixelWidth: Int, pixelHeight: Int) -> CGImage? {
        autoreleasepool {
            let crop = page.bounds(for: .cropBox)
            let rotation = ((page.rotation % 360) + 360) % 360
            let size = rotation % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
            let (stride, overflowsRow) = pixelWidth.multipliedReportingOverflow(by: 4)
            guard pixelWidth > 0, pixelHeight > 0, !overflowsRow,
                  !stride.multipliedReportingOverflow(by: pixelHeight).overflow,
                  size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                  let context = CGContext(
                    data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                    bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else {
                return nil
            }
            let box = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(box)
            context.interpolationQuality = .medium
            let scale = min(box.width / size.width, box.height / size.height)
            context.translateBy(x: (box.width - size.width * scale) / 2,
                                y: (box.height - size.height * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: context)
            return context.makeImage()
        }
    }

    public func statistics() async -> ThumbnailStatistics {
        switch backend {
        case .custom(let decoder):
            return ThumbnailStatistics(decoderOpens: await decoder.opens, renders: await decoder.renders, cache: cache.statistics)
        case .hybrid(let slots):
            var opens = 0
            var renders = 0
            for slot in slots {
                opens += await slot.opens
                renders += await slot.renders
            }
            return ThumbnailStatistics(decoderOpens: opens, renders: renders, cache: cache.statistics)
        }
    }

    private func enqueue(_ request: ThumbnailRequest) -> Job {
        if let job = jobs[request.key] { return job }
        let job = Job(request, sequence: nextSequence)
        nextSequence &+= 1
        jobs[request.key] = job
        return job
    }

    private func cancelWaiter(_ id: UUID, for key: ThumbnailKey) {
        guard let job = jobs[key], let waiter = job.waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if job.waiters.isEmpty && !job.prefetched { cancelJob(key) }
    }

    private func cancelJob(_ key: ThumbnailKey) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        activeRenders.removeValue(forKey: key)?.cancel()
        for waiter in job.waiters.values { waiter.resume(throwing: CancellationError()) }
    }

    private func nextIdleSlot() -> Int? {
        for index in 0..<backend.maxConcurrency where !busySlots.contains(index) {
            return index
        }
        return nil
    }

    private func nextPendingJob() -> Job? {
        jobs.values
            .filter { !$0.running }
            .min {
                if $0.waiters.isEmpty != $1.waiters.isEmpty { return !$0.waiters.isEmpty }
                return $0.sequence < $1.sequence
            }
    }

    private func schedule() {
        while let slotIndex = nextIdleSlot(), let job = nextPendingJob() {
            job.running = true
            busySlots.insert(slotIndex)
            let request = job.request
            let renderTask: Task<CGImage, any Error>
            switch backend {
            case .custom(let decoder):
                renderTask = Task { try await decoder.render(request) }
            case .hybrid(let slots):
                let slot = slots[slotIndex]
                renderTask = Task { try await slot.render(request) }
            }
            activeRenders[request.key] = renderTask
            Task { await self.complete(job: job, slotIndex: slotIndex, task: renderTask) }
        }
    }

    private func complete(job: Job, slotIndex: Int, task: Task<CGImage, any Error>) async {
        let result = await task.result
        busySlots.remove(slotIndex)
        if activeRenders[job.request.key] == task {
            activeRenders.removeValue(forKey: job.request.key)
        }
        if jobs[job.request.key] === job {
            jobs[job.request.key] = nil
            if case .success(let image) = result {
                cache.insert(image, for: job.request.key, cost: image.bytesPerRow * image.height)
            }
            for waiter in job.waiters.values { waiter.resume(with: result) }
        }
        schedule()
    }
}
