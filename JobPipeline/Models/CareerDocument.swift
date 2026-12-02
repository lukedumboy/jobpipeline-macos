import Foundation

nonisolated struct CareerDocumentSummary: Identifiable, Equatable {
    let id: String
    let title: String
    let revision: String
    let updatedAt: String
}

nonisolated struct CareerDocument: Equatable {
    let summary: CareerDocumentSummary
    let markdown: String
}

nonisolated struct CareerDocumentInput {
    let title: String
    let markdown: String

    static func readMarkdown(at url: URL) throws -> Self {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard ["md", "markdown"].contains(url.pathExtension.lowercased()),
              let markdown = String(validating: try Data(contentsOf: url), as: UTF8.self) else {
            throw CareerDocumentError.invalidMarkdown
        }
        return Self(title: url.deletingPathExtension().lastPathComponent, markdown: markdown)
    }

    func writeMarkdown(to url: URL) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        try Data(markdown.utf8).write(to: url, options: .atomic)
    }
}

// Use typed JSON in both directions. JSONSerialization can drop a leading
// U+FEFF inside a string value, even when the JSON itself has no encoding BOM.
nonisolated struct CareerDocumentBridgeRequest: Decodable {
    private static let types = [
        "list_career_documents", "get_career_document", "create_career_document",
        "update_career_document", "delete_career_document",
    ]

    let requestId: String
    let type: String
    let deadlineMs: Double?
    let payload: CareerDocumentMCPRequest?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try values.decode(String.self, forKey: .requestId)
        type = try values.decode(String.self, forKey: .type)
        guard Self.types.contains(type) else { throw CareerDocumentMCPError.validationError }
        deadlineMs = try? values.decode(Double.self, forKey: .deadlineMs)
        payload = try? values.decode(CareerDocumentMCPRequest.self, forKey: .payload)
    }

    private enum CodingKeys: String, CodingKey { case requestId, type, deadlineMs, payload }
}

nonisolated struct CareerDocumentBridgeResult: Encodable {
    let requestId: String
    let result: CareerDocumentMCPResponse

    let ok = true
}

nonisolated struct CareerDocumentMCPRequest: Decodable {
    struct Patch: Decodable {
        let title: String?
        let markdown: String?

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            title = values.contains(.title) ? try values.decode(String.self, forKey: .title) : nil
            markdown = values.contains(.markdown) ? try values.decode(String.self, forKey: .markdown) : nil
        }

        private enum CodingKeys: String, CodingKey { case title, markdown }
    }

    let expectedProjectID: String?
    let documentID: String?
    let expectedRevision: String?
    let title: String?
    let markdown: String?
    let patch: Patch?
    let idempotencyKey: String?

    private enum CodingKeys: String, CodingKey {
        case expectedProjectID = "expected_project_id"
        case documentID = "document_id"
        case expectedRevision = "expected_revision"
        case idempotencyKey = "idempotency_key"
        case title, markdown, patch
    }
}

nonisolated struct CareerDocumentMCPResponse: Encodable {
    struct Document: Encodable {
        let id: String
        let title: String
        let revision: String
        let updated_at: String
        let markdown: String?

        init(_ summary: CareerDocumentSummary, markdown: String? = nil) {
            id = summary.id
            title = summary.title
            revision = summary.revision
            updated_at = summary.updatedAt
            self.markdown = markdown
        }
    }

    let project_id: String
    var total: Int? = nil
    var documents: [Document]? = nil
    var document: Document? = nil
    var document_id: String? = nil
    var deleted: Bool? = nil
}

nonisolated enum CareerDocumentMCPError: String, Error {
    case noOpenProject = "no_open_project"
    case projectMismatch = "project_mismatch"
    case validationError = "validation_error"
    case idempotencyConflict = "idempotency_conflict"
}

nonisolated enum CareerDocumentError: LocalizedError {
    case invalidTitle
    case invalidMarkdown
    case invalidExportExtension
    case notFound
    case revisionConflict
    case workspaceChanged

    var errorDescription: String? {
        switch self {
        case .invalidTitle: String(localized: "career.documents.error.title")
        case .invalidMarkdown: String(localized: "career.documents.error.utf8")
        case .invalidExportExtension: String(localized: "career.documents.error.extension")
        case .notFound: String(localized: "career.documents.error.notFound")
        case .revisionConflict: String(localized: "career.documents.error.conflict")
        case .workspaceChanged: String(localized: "career.documents.error.workspace")
        }
    }
}
