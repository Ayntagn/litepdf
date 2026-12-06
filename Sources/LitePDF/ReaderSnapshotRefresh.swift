import DocumentStore
import Foundation
import ReaderCore

@MainActor
final class ReaderSnapshotRefresh {
    private weak var session: DocumentSession?
    private var textRevision: DocumentRevision?
    private var installedSearchRevision: DocumentRevision?
    private var contentRevision: DocumentRevision?
    private var layoutRevision: DocumentRevision?
    private var searchAndThumbnails: Task<Void, Never>?
    private var thumbnailsOnly: Task<Void, Never>?
    private let debounce: Duration
    private let preferSurgicalRefresh: Bool
    private let snapshot: @MainActor (DocumentSession) async throws -> Data

    init(debounce: Duration = .milliseconds(300)) {
        self.debounce = debounce
        self.preferSurgicalRefresh = true
        self.snapshot = { try await $0.pageSnapshotData() }
    }

    init(debounce: Duration = .milliseconds(300),
         preferSurgicalRefresh: Bool = false,
         snapshot: @escaping @MainActor (DocumentSession) async throws -> Data) {
        self.debounce = debounce
        self.preferSurgicalRefresh = preferSurgicalRefresh
        self.snapshot = snapshot
    }

    func update(_ session: DocumentSession, sidebar: SidebarContainerViewController) {
        if self.session !== session {
            cancel()
            self.session = session
        }
        let content = session.pageContentRevision
        guard content != contentRevision else { return }
        let textChanged = textRevision != session.pageTextRevision
        let layoutChanged = layoutRevision != session.pageLayoutRevision
        textRevision = session.pageTextRevision
        contentRevision = content
        layoutRevision = session.pageLayoutRevision

        thumbnailsOnly?.cancel()
        if layoutChanged && textChanged { sidebar.thumbnails.setSession(session) }
        if textChanged {
            searchAndThumbnails?.cancel()
            sidebar.search.prepareForRevision()
            searchAndThumbnails = refresh(session, sidebar: sidebar, includeSearch: true, delay: .zero)
        } else if preferSurgicalRefresh,
                  sidebar.thumbnails.snapshotRevision != nil,
                  !session.lastModifiedPageIDs.isEmpty {
            // Surgical fast path: only re-render the edited page(s) in-place, preserving all
            // untouched cached thumbnails and avoiding full-document PDF serialization to disk.
            sidebar.thumbnails.refreshEditedPages(session.lastModifiedPageIDs, revision: content)
        } else {
            if layoutChanged { sidebar.thumbnails.setSession(session) }
            thumbnailsOnly = refresh(session, sidebar: sidebar, includeSearch: false, delay: layoutChanged ? .zero : debounce)
        }
    }

    private func refresh(_ session: DocumentSession, sidebar: SidebarContainerViewController,
                         includeSearch: Bool, delay: Duration) -> Task<Void, Never> {
        let text = session.pageTextRevision
        let requestedContent = session.pageContentRevision
        return Task { [weak self, weak sidebar] in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                try Task.checkCancellation()
                guard let self, let sidebar, self.session === session, session.pageTextRevision == text else { return }
                let content = session.pageContentRevision
                guard includeSearch || (requestedContent == content && sidebar.thumbnails.snapshotRevision != content)
                else { return }
                let data = try await snapshot(session)
                try Task.checkCancellation()
                guard self.session === session, session.pageTextRevision == text else { return }
                // A later annotation can supersede this image while the page text and order are still current.
                if installedSearchRevision != text {
                    installedSearchRevision = text
                    sidebar.search.install(data, pageIDs: session.identities.pageIDs, password: session.unlockPassword)
                    if !includeSearch { searchAndThumbnails?.cancel() }
                }
                if session.pageContentRevision == content, sidebar.thumbnails.snapshotRevision != content {
                    sidebar.thumbnails.install(data, revision: content, password: session.unlockPassword)
                    if includeSearch { thumbnailsOnly?.cancel() }
                }
            } catch {
                guard !Task.isCancelled, self?.session === session, session.pageTextRevision == text else { return }
                if includeSearch, self?.installedSearchRevision != text { sidebar?.search.snapshotFailed(error) }
                if session.pageContentRevision == requestedContent { sidebar?.thumbnails.snapshotFailed(error) }
            }
        }
    }

    func cancel() {
        searchAndThumbnails?.cancel()
        thumbnailsOnly?.cancel()
        searchAndThumbnails = nil
        thumbnailsOnly = nil
        session = nil
        contentRevision = nil
        layoutRevision = nil
        textRevision = nil
        installedSearchRevision = nil
    }
}
