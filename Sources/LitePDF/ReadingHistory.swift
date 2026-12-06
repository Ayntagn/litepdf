import Foundation
import ReaderCore

/// Bounded Back/Forward navigation history stack per reader window.
@MainActor
final class ReadingHistory {
    private let maxEntries = 64
    private var backStack: [PageAnchor] = []
    private var forwardStack: [PageAnchor] = []

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func reset() {
        backStack.removeAll()
        forwardStack.removeAll()
    }

    /// Record the origin anchor right before a non-sequential navigation jump.
    func recordJump(from origin: PageAnchor, to destination: PageID) {
        guard origin.pageID != destination else { return }
        if let last = backStack.last, last.pageID == origin.pageID {
            backStack[backStack.count - 1] = origin
        } else {
            backStack.append(origin)
            if backStack.count > maxEntries { backStack.removeFirst() }
        }
        forwardStack.removeAll()
    }

    func goBack(from current: PageAnchor?) -> PageAnchor? {
        guard let target = backStack.popLast() else { return nil }
        if let current { forwardStack.append(current) }
        return target
    }

    func goForward(from current: PageAnchor?) -> PageAnchor? {
        guard let target = forwardStack.popLast() else { return nil }
        if let current { backStack.append(current) }
        return target
    }

    /// Prune entries referencing pages deleted from the document.
    func prune(validPageIDs: Set<PageID>) {
        backStack.removeAll { !validPageIDs.contains($0.pageID) }
        forwardStack.removeAll { !validPageIDs.contains($0.pageID) }
    }
}
