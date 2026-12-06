import Foundation
import ReaderCore

public struct ThumbnailKey: Hashable, Sendable {
    public let revision: DocumentRevision
    public let pageID: PageID
    public let rotation: Int
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(revision: DocumentRevision, pageID: PageID, rotation: Int, pixelWidth: Int, pixelHeight: Int) {
        self.revision = revision
        self.pageID = pageID
        self.rotation = ((rotation % 360) + 360) % 360
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct CacheStatistics: Equatable, Sendable {
    public let count: Int
    public let bytes: Int
    public let hits: Int
    public let misses: Int
}

/// The lock protects the index, recency list and counters as one operation.
public final class ByteCostedLRUCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private final class Node {
        let key: Key
        let value: Value
        let cost: Int
        weak var previous: Node?
        var next: Node?

        init(_ key: Key, _ value: Value, _ cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    public let byteLimit: Int
    private let lock = NSLock()
    private var index = [Key: Node]()
    private var newest: Node?
    private var oldest: Node?
    private var bytes = 0
    private var hits = 0
    private var misses = 0

    public init(byteLimit: Int = 24 * 1024 * 1024) {
        self.byteLimit = max(0, byteLimit)
    }

    public var statistics: CacheStatistics {
        lock.withLock { CacheStatistics(count: index.count, bytes: bytes, hits: hits, misses: misses) }
    }

    public func contains(_ key: Key) -> Bool {
        lock.withLock { index[key] != nil }
    }

    public func value(for key: Key) -> Value? {
        lock.withLock {
            guard let node = index[key] else {
                misses += 1
                return nil
            }
            hits += 1
            if node !== newest {
                unlink(node)
                prepend(node)
            }
            return node.value
        }
    }

    public func insert(_ value: Value, for key: Key, cost: Int) {
        lock.withLock {
            if let old = index[key] { remove(old) }
            guard cost > 0, cost <= byteLimit else { return }
            while bytes > byteLimit - cost, let oldest { remove(oldest) }
            let node = Node(key, value, cost)
            prepend(node)
            index[key] = node
            bytes += cost
        }
    }

    public func trim(toBytes limit: Int) {
        let target = max(0, min(limit, byteLimit))
        lock.withLock {
            while bytes > target, let oldest { remove(oldest) }
        }
    }

    public func removeAll() {
        lock.withLock {
            index.removeAll(keepingCapacity: false)
            newest = nil
            oldest = nil
            bytes = 0
        }
    }

    public func remove(where predicate: (Key) -> Bool) {
        lock.withLock {
            let doomed = index.values.filter { predicate($0.key) }
            for node in doomed { remove(node) }
        }
    }

    private func prepend(_ node: Node) {
        node.next = newest
        newest?.previous = node
        newest = node
        if oldest == nil { oldest = node }
    }

    private func unlink(_ node: Node) {
        if let previous = node.previous { previous.next = node.next } else { newest = node.next }
        if let next = node.next { next.previous = node.previous } else { oldest = node.previous }
        node.previous = nil
        node.next = nil
    }

    private func remove(_ node: Node) {
        unlink(node)
        index[node.key] = nil
        bytes -= node.cost
    }
}
