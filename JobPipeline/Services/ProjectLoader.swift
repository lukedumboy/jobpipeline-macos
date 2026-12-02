import Foundation

/// Reads historical JSONL for import and migration validation.
struct ProjectLoader {
    func load(rootURL: URL) throws -> JobProject {
        try ProjectValidator.validate(rootURL: rootURL)
        let applications = try decodeJSONLines(
            at: rootURL.appendingPathComponent("data/applications.jsonl"),
            as: JobApplication.self
        )
        let events = try decodeJSONLines(
            at: rootURL.appendingPathComponent("data/events.jsonl"),
            as: JobEvent.self
        )
        let inboxURL = rootURL.appendingPathComponent("data/inbox.jsonl")
        let inboxItems: [JobInboxItem]
        if FileManager.default.fileExists(atPath: inboxURL.path(percentEncoded: false)) {
            inboxItems = try decodeJSONLines(at: inboxURL, as: JobInboxItem.self)
        } else {
            // Inbox was introduced after the initial project layout. Its absence
            // must never invalidate an existing Applications/Events project.
            inboxItems = []
        }
        return JobProject(rootURL: rootURL, applications: applications, events: events, inboxItems: inboxItems)
    }

    private func decodeJSONLines<T: Decodable>(at url: URL, as type: T.Type) throws -> [T] {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw ProjectError.unreadableFile(url.lastPathComponent)
        }

        let decoder = JSONDecoder()
        return try text.split(whereSeparator: \.isNewline).enumerated().compactMap { index, rawLine in
            let line = String(rawLine)
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            do {
                return try decoder.decode(T.self, from: Data(line.utf8))
            } catch {
                throw ProjectError.jsonlDecoding(
                    file: url.lastPathComponent,
                    line: index + 1,
                    description: error.localizedDescription
                )
            }
        }
    }
}
