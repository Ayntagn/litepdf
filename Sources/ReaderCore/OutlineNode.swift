import Foundation

public enum OutlineAction: Codable, Equatable, Sendable {
    case url(URL)
    case named(Int)
    case resetForm(fields: [String]?, includesListedFields: Bool)
    case unsupported(type: String, fingerprint: Data?)
}

public struct OutlineNode: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var anchor: PageAnchor?
    public var action: OutlineAction?
    public var isFolder: Bool { anchor == nil && action == nil }
    public var isOpen: Bool
    public var children: [OutlineNode]

    public init(
        id: UUID = UUID(), title: String, anchor: PageAnchor? = nil, action: OutlineAction? = nil,
        isOpen: Bool = false, children: [OutlineNode] = []
    ) {
        self.id = id
        self.title = title
        self.anchor = anchor
        self.action = action
        self.isOpen = isOpen
        self.children = children
    }
}

public enum OutlineEditError: Error, Equatable, Sendable {
    case missingNode(UUID), duplicateID(UUID), invalidIndex(Int), cycle, noPreviousSibling, alreadyAtRoot
}

public extension Array where Element == OutlineNode {
    func flattened() -> [OutlineNode] {
        var result: [OutlineNode] = []
        var stack = Array(reversed())
        while let node = stack.popLast() {
            result.append(node)
            stack.append(contentsOf: node.children.reversed())
        }
        return result
    }

    func find(_ id: UUID) -> OutlineNode? {
        for node in self {
            if node.id == id { return node }
            if let found = node.children.find(id) { return found }
        }
        return nil
    }

    func location(of id: UUID) -> (parent: UUID?, index: Int)? {
        guard let path = try? path(to: id), let index = path.last else { return nil }
        var siblings = self
        var parent: UUID?
        for ancestor in path.dropLast() {
            let node = siblings[ancestor]
            parent = node.id
            siblings = node.children
        }
        return (parent, index)
    }

    mutating func insert(_ node: OutlineNode, under parentID: UUID? = nil, at index: Int? = nil) throws {
        var used = Set(flattened().map(\.id))
        for entry in [node].flattened() where !used.insert(entry.id).inserted {
            throw OutlineEditError.duplicateID(entry.id)
        }
        let path = try parentID.map { try self.path(to: $0) } ?? []
        try withChildren(at: path[...]) { siblings in
            let offset = index ?? siblings.count
            guard (0...siblings.count).contains(offset) else { throw OutlineEditError.invalidIndex(offset) }
            siblings.insert(node, at: offset)
        }
    }

    @discardableResult
    mutating func remove(_ id: UUID) throws -> OutlineNode {
        let path = try path(to: id)
        return withChildren(at: path.dropLast()) { $0.remove(at: path[path.count - 1]) }
    }

    mutating func rename(_ id: UUID, to title: String) throws {
        try update(id) { $0.title = title }
    }

    mutating func setDestination(_ anchor: PageAnchor, for id: UUID) throws {
        try update(id) {
            $0.anchor = anchor
            $0.action = nil
        }
    }

    mutating func setOpen(_ open: Bool, for id: UUID) throws {
        try update(id) { $0.isOpen = open }
    }

    private mutating func update(_ id: UUID, _ body: (inout OutlineNode) -> Void) throws {
        let path = try path(to: id)
        withChildren(at: path.dropLast()) { body(&$0[path[path.count - 1]]) }
    }

    /// The index is the final position among the new parent's children, after detaching the node.
    mutating func move(_ id: UUID, under parentID: UUID?, at index: Int? = nil) throws {
        let source = try path(to: id)
        if let parentID, try path(to: parentID).starts(with: source) { throw OutlineEditError.cycle }
        var edited = self
        let moved = try edited.remove(id)
        try edited.insert(moved, under: parentID, at: index)
        self = edited
    }

    mutating func indent(_ id: UUID) throws {
        let path = try path(to: id)
        let index = path[path.count - 1]
        guard index > 0 else { throw OutlineEditError.noPreviousSibling }
        let previous = withChildren(at: path.dropLast()) { $0[index - 1].id }
        try move(id, under: previous)
    }

    mutating func outdent(_ id: UUID) throws {
        let path = try path(to: id)
        guard path.count >= 2 else { throw OutlineEditError.alreadyAtRoot }
        let grandparentPath = path.dropLast(2)
        let grandparent = grandparentPath.last.map { index in
            withChildren(at: grandparentPath.dropLast()) { $0[index].id }
        }
        try move(id, under: grandparent, at: path[path.count - 2] + 1)
    }

    private func path(to id: UUID) throws -> [Int] {
        func locate(in nodes: [OutlineNode], path: inout [Int]) -> Bool {
            for (index, node) in nodes.enumerated() {
                path.append(index)
                if node.id == id || locate(in: node.children, path: &path) { return true }
                path.removeLast()
            }
            return false
        }
        var result: [Int] = []
        guard locate(in: self, path: &result) else { throw OutlineEditError.missingNode(id) }
        return result
    }

    private mutating func withChildren<T>(
        at path: ArraySlice<Int>, _ body: (inout [OutlineNode]) throws -> T
    ) rethrows -> T {
        guard let index = path.first else { return try body(&self) }
        return try self[index].children.withChildren(at: path.dropFirst(), body)
    }
}
