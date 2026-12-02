import Foundation
import GRDB

struct SQLiteCareerDocumentRepository {
    let database: ProjectDatabase

    func list() throws -> [CareerDocumentSummary] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, title, revision, updated_at FROM career_documents
                ORDER BY updated_at DESC, id ASC
                """).map(Self.summary)
        }
    }

    func document(id: String) throws -> CareerDocument {
        try database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM career_documents WHERE id = ?", arguments: [id]) else {
                throw CareerDocumentError.notFound
            }
            return CareerDocument(summary: Self.summary(row), markdown: row["content_markdown"])
        }
    }

    func create(_ inputs: [CareerDocumentInput]) throws -> [CareerDocument] {
        let inputs = try inputs.map(Self.validated)
        return try database.queue.write { db in
            try inputs.map { input in
                let summary = CareerDocumentSummary(
                    id: UUID().uuidString, title: input.title, revision: UUID().uuidString, updatedAt: Self.timestamp()
                )
                try db.execute(sql: """
                    INSERT INTO career_documents (id, title, content_markdown, revision, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    """, arguments: [summary.id, summary.title, input.markdown, summary.revision, summary.updatedAt])
                return CareerDocument(summary: summary, markdown: input.markdown)
            }
        }
    }

    func update(id: String, expectedRevision: String, input: CareerDocumentInput) throws -> CareerDocument {
        let input = try Self.validated(input)
        return try database.queue.write { db in
            let summary = CareerDocumentSummary(
                id: id, title: input.title, revision: UUID().uuidString, updatedAt: Self.timestamp()
            )
            try db.execute(sql: """
                UPDATE career_documents SET title = ?, content_markdown = ?, revision = ?, updated_at = ?
                WHERE id = ? AND revision = ?
                """, arguments: [summary.title, input.markdown, summary.revision, summary.updatedAt, id, expectedRevision])
            guard db.changesCount == 1 else { throw CareerDocumentError.revisionConflict }
            return CareerDocument(summary: summary, markdown: input.markdown)
        }
    }

    func delete(id: String, expectedRevision: String) throws {
        try database.queue.write { db in
            try db.execute(sql: "DELETE FROM career_documents WHERE id = ? AND revision = ?", arguments: [id, expectedRevision])
            guard db.changesCount == 1 else { throw CareerDocumentError.revisionConflict }
        }
    }

    private nonisolated static func summary(_ row: Row) -> CareerDocumentSummary {
        CareerDocumentSummary(id: row["id"], title: row["title"], revision: row["revision"], updatedAt: row["updated_at"])
    }

    private nonisolated static func validated(_ input: CareerDocumentInput) throws -> CareerDocumentInput {
        let title = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw CareerDocumentError.invalidTitle }
        return CareerDocumentInput(title: title, markdown: input.markdown)
    }

    private nonisolated static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: .now)
    }
}
