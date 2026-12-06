import CryptoKit
import PDFKit
import ReaderCore

/// PDFKit can expose a folder for an unrecognized /A, and some native PDFAction subclasses
/// omit operands when written. Inspect the stored dictionary before projecting it into an editable action.
enum StoredOutlineAction {
    static func dictionary(_ key: String, in parent: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(parent, key, &value) ? value : nil
    }

    private static func object(_ key: String, in dictionary: CGPDFDictionaryRef?) -> CGPDFObjectRef? {
        guard let dictionary else { return nil }
        var value: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dictionary, key, &value) ? value : nil
    }

    private static func name(_ key: String, in dictionary: CGPDFDictionaryRef?) -> String? {
        guard let dictionary else { return nil }
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(validatingCString: value)
    }

    static func read(_ native: PDFAction?, stored: CGPDFDictionaryRef?, hasDestination: Bool) -> OutlineAction? {
        let raw = object("A", in: stored)
        let dictionary = stored.flatMap { Self.dictionary("A", in: $0) }
        let type = name("S", in: dictionary) ?? native?.type
        func unsupported(_ label: String) -> OutlineAction {
            .unsupported(type: label, fingerprint: raw.flatMap(fingerprint))
        }
        guard let type else {
            if raw != nil { return unsupported("unrecognized") }
            if !hasDestination, let dest = object("Dest", in: stored) {
                return .unsupported(type: "unresolved destination", fingerprint: fingerprint(dest))
            }
            return nil
        }
        // PDFAction.h documents that /Launch also maps to PDFActionURL. Recreating it as
        // /URI, or recreating a chained /Next as just its first action, changes its meaning.
        let fields: Set<String>
        switch type {
        case "GoTo": fields = ["D"]
        case "URI": fields = ["URI"]
        case "Named": fields = ["N"]
        case "ResetForm": fields = ["Fields", "Flags"]
        default:
            // Quartz currently serializes PDFActionRemoteGoTo as << /S /GoToR >>, dropping /F and /D.
            return unsupported(type)
        }
        if let dictionary {
            let allowed = fields.union(["Type", "S"])
            var complete = true
            CGPDFDictionaryApplyBlock(dictionary, { key, _, _ in
                complete = String(validatingCString: key).map(allowed.contains) == true
                return complete
            }, nil)
            if !complete { return unsupported(type) }
        }
        switch native {
        case is PDFActionGoTo where hasDestination && type == "GoTo": return nil
        case let link as PDFActionURL where type == "URI":
            guard let url = link.url else { return unsupported(type) }
            return .url(url)
        case let named as PDFActionNamed where type == "Named" && named.name != .none:
            return .named(named.name.rawValue)
        case let reset as PDFActionResetForm where type == "ResetForm":
            // /Fields may reference field dictionaries as well as names. Only names can be
            // reconstructed by PDFActionResetForm's public setter.
            if let dictionary {
                var flags: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(dictionary, "Flags", &flags), flags != 0 && flags != 1 {
                    return unsupported(type)
                }
                if let values = object("Fields", in: dictionary) {
                    var entries: CGPDFArrayRef?
                    guard CGPDFObjectGetValue(values, .array, &entries), let entries,
                          (0..<CGPDFArrayGetCount(entries)).allSatisfy({ index in
                              var text: CGPDFStringRef?
                              return CGPDFArrayGetString(entries, index, &text)
                          }) else { return unsupported(type) }
                }
            }
            return .resetForm(fields: reset.fields, includesListedFields: reset.fieldsIncludedAreCleared)
        default: return unsupported(type)
        }
    }

    // A read-only fingerprint allows a save that leaves a foreign action untouched to verify
    // its operands independently. Bound graph traversal; streams or indirect cycles cannot be
    // verified here and cause publication to fail closed.
    private static func fingerprint(_ object: CGPDFObjectRef) -> Data? {
        var remaining = 512
        var byteBudget = 65_536
        func value(_ item: CGPDFObjectRef, depth: Int) -> Any? {
            guard remaining > 0, depth < 32 else { return nil }
            remaining -= 1
            switch CGPDFObjectGetType(item) {
            case .null: return ["null"]
            case .boolean:
                var flag: CGPDFBoolean = 0
                guard CGPDFObjectGetValue(item, .boolean, &flag) else { return nil }
                return ["boolean", Int(flag)]
            case .integer, .real:
                var number: CGPDFReal = 0
                guard CGPDFObjectGetValue(item, .real, &number), number.isFinite else { return nil }
                return ["number", number]
            case .name:
                var pointer: UnsafePointer<CChar>?
                guard CGPDFObjectGetValue(item, .name, &pointer), let pointer,
                      let key = String(validatingCString: pointer), key.utf8.count <= byteBudget else { return nil }
                byteBudget -= key.utf8.count
                return ["name", key]
            case .string:
                var string: CGPDFStringRef?
                guard CGPDFObjectGetValue(item, .string, &string), let string else { return nil }
                let count = CGPDFStringGetLength(string)
                guard count <= byteBudget else { return nil }
                byteBudget -= count
                if count == 0 { return ["string", ""] }
                guard let pointer = CGPDFStringGetBytePtr(string) else { return nil }
                let bytes = Data(bytes: pointer, count: count)
                return ["string", bytes.base64EncodedString()]
            case .array:
                var array: CGPDFArrayRef?
                guard CGPDFObjectGetValue(item, .array, &array), let array, CGPDFArrayGetCount(array) <= remaining else { return nil }
                var entries: [Any] = []
                for index in 0..<CGPDFArrayGetCount(array) {
                    var entry: CGPDFObjectRef?
                    guard CGPDFArrayGetObject(array, index, &entry), let entry,
                          let decoded = value(entry, depth: depth + 1) else { return nil }
                    entries.append(decoded)
                }
                return ["array", entries]
            case .dictionary:
                var dictionary: CGPDFDictionaryRef?
                guard CGPDFObjectGetValue(item, .dictionary, &dictionary), let dictionary,
                      CGPDFDictionaryGetCount(dictionary) <= remaining else { return nil }
                var entries = [String: Any]()
                CGPDFDictionaryApplyBlock(dictionary, { key, entry, _ in
                    guard let name = String(validatingCString: key), name.utf8.count <= byteBudget else { return false }
                    byteBudget -= name.utf8.count
                    guard let content = value(entry, depth: depth + 1) else { return false }
                    entries[name] = content
                    return true
                }, nil)
                guard entries.count == CGPDFDictionaryGetCount(dictionary) else { return nil }
                return ["dictionary", entries]
            case .stream: return nil
            @unknown default: return nil
            }
        }
        guard let representation = value(object, depth: 0),
              let data = try? JSONSerialization.data(withJSONObject: representation, options: [.sortedKeys]) else { return nil }
        return Data(SHA256.hash(data: data))
    }
}
