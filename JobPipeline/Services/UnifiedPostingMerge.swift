import Foundation

/// A lossless merge proposal. Conflicting values remain available separately;
/// callers must persist them before using `postingJSON` as an authority.
nonisolated struct UnifiedPostingMergeResult: Equatable {
    struct Conflict: Equatable {
        let path: String
        /// nil denotes a missing key; the JSON string "null" denotes an
        /// explicitly present null. This preserves source provenance.
        let primaryJSON: String?
        let secondaryJSON: String
    }
    let postingJSON: String
    let conflicts: [Conflict]
}

nonisolated enum UnifiedPostingMergeError: Error {
    case invalidJSON
}

nonisolated enum UnifiedPostingMerge {
    /// The primary value wins when both sides contain incompatible values.
    /// Missing values and unknown keys from either side are retained. Arrays
    /// are atomic, so distinct nonempty arrays are recorded as conflicts.
    static func merge(primary: String, secondary: String) throws -> UnifiedPostingMergeResult {
        func decode(_ raw: String) throws -> [String: Any] {
            guard let data = raw.data(using: .utf8),
                  let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw UnifiedPostingMergeError.invalidJSON
            }
            return value
        }
        func encode(_ value: Any) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
            return String(decoding: data, as: UTF8.self)
        }
        func missing(_ value: Any?) -> Bool {
            guard let value, !(value is NSNull) else { return true }
            if let value = value as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let value = value as? [Any] { return value.isEmpty }
            return false
        }
        func truncated(_ value: String) -> Bool {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.hasSuffix("...") || text.hasSuffix("…")
        }
        func normalized(_ value: String) -> String {
            value.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { !$0.isWhitespace && !$0.isPunctuation }
        }
        func pointer(_ path: [String]) -> String {
            "/" + path.map { $0.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1") }.joined(separator: "/")
        }
        var conflicts: [UnifiedPostingMergeResult.Conflict] = []
        func combine(_ left: [String: Any], _ right: [String: Any], path: [String]) throws -> [String: Any] {
            var result = left
            for key in right.keys.sorted() {
                guard let next = right[key] else { continue }
                let current = result[key]
                let childPath = path + [key]
                if missing(current) {
                    if !missing(next) || current == nil {
                        conflicts.append(.init(path: pointer(childPath), primaryJSON: try current.map(encode), secondaryJSON: try encode(next)))
                        result[key] = next
                    } else if let current, try encode(current) != encode(next) {
                        conflicts.append(.init(path: pointer(childPath), primaryJSON: try encode(current), secondaryJSON: try encode(next)))
                    }
                    continue
                }
                if missing(next) {
                    if let current, try encode(current) != encode(next) {
                        conflicts.append(.init(path: pointer(childPath), primaryJSON: try encode(current), secondaryJSON: try encode(next)))
                    }
                    continue
                }
                if let oldObject = current as? [String: Any], let newObject = next as? [String: Any] {
                    result[key] = try combine(oldObject, newObject, path: childPath)
                    continue
                }
                let companyName = childPath == ["company", "name"] || childPath == ["company", "short_name"]
                if companyName, let old = current as? String, let new = next as? String {
                    if truncated(new) && !truncated(old) {
                        conflicts.append(.init(path: pointer(childPath), primaryJSON: try encode(old), secondaryJSON: try encode(new)))
                        continue
                    }
                    if truncated(old) && !truncated(new) {
                        let trimmed = old.trimmingCharacters(in: .whitespacesAndNewlines)
                        let prefix = trimmed.hasSuffix("...") ? String(trimmed.dropLast(3)) : String(trimmed.dropLast())
                        let key = normalized(prefix)
                        if !key.isEmpty && normalized(new).hasPrefix(key) {
                            conflicts.append(.init(path: pointer(childPath), primaryJSON: try encode(old), secondaryJSON: try encode(new)))
                            result[childPath.last!] = new
                            continue
                        }
                    }
                }
                let oldJSON = try encode(current!)
                let newJSON = try encode(next)
                if oldJSON != newJSON {
                    conflicts.append(.init(path: pointer(childPath), primaryJSON: oldJSON, secondaryJSON: newJSON))
                }
            }
            return result
        }
        let combined = try combine(decode(primary), decode(secondary), path: [])
        return .init(postingJSON: try encode(combined), conflicts: conflicts)
    }
}
