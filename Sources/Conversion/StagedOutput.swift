import Darwin
import Foundation

struct StagedOutput {
    let destination: URL
    let temporary: URL

    init(_ destination: URL) {
        self.destination = destination
        self.temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".LitePDF-\(UUID().uuidString).tmp")
    }

    func discard() {
        try? FileManager.default.removeItem(at: temporary)
    }

    /// The sibling and the destination share a volume, so rename is the publication point.
    func publish(replacingExisting: Bool) throws {
        try Task.checkCancellation()
        let status = replacingExisting
            ? Darwin.rename(temporary.path, destination.path)
            : Darwin.renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL))
        if status != 0 {
            let error = errno
            if !replacingExisting, error == EEXIST { throw ConversionError.existingImage(destination) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error),
                          userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    /// The folder panel authorizes creation. An existing image always belongs to its owner.
    static func publishImages(_ outputs: [StagedOutput]) throws {
        var published = [URL]()
        do {
            for output in outputs {
                try output.publish(replacingExisting: false)
                published.append(output.destination)
            }
        } catch {
            for url in published { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
}
