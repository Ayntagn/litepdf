import Dispatch
import Foundation

public enum MemoryPressureLevel: Sendable, Equatable {
    case normal
    case warning
    case critical
}

/// Shared macOS memory-pressure dispatcher so caches and idle workers shrink immediately
/// when the system reports warning or critical memory pressure.
public final class MemoryPressureMonitor: @unchecked Sendable {
    public static let shared = MemoryPressureMonitor()

    private let lock = NSLock()
    private var observers: [UUID: @Sendable (MemoryPressureLevel) -> Void] = [:]
    private let source: any DispatchSourceMemoryPressure

    private init() {
        let queue = DispatchQueue(label: "dev.litepdf.memory-pressure", qos: .utility)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            let level: MemoryPressureLevel
            if event.contains(.critical) {
                level = .critical
            } else if event.contains(.warning) {
                level = .warning
            } else {
                level = .normal
            }
            self.broadcast(level)
        }
        source.resume()
    }

    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable (MemoryPressureLevel) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: id) }
    }

    public func simulate(_ level: MemoryPressureLevel) {
        broadcast(level)
    }

    private func broadcast(_ level: MemoryPressureLevel) {
        let snapshot = lock.withLock { Array(observers.values) }
        for handler in snapshot { handler(level) }
    }
}
