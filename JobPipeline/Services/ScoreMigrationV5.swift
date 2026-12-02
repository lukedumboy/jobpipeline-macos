import Foundation
import GRDB

/// Explicit v5 migration. The caller supplies a GRDB write transaction.
nonisolated enum ScoreMigrationV5 {
    enum MigrationError: Error {
        case incompleteSchema
        case unknownRating(String)
    }
    static func migrate(_ db: Database) throws {
        let existing = Set(try db.columns(in: "applications").map(\.name))
        let additions: Set<String> = ["match_score", "score_origin", "eligibility", "rating_policy_version"]
        if additions.isSubset(of: existing) { return }
        guard existing.isDisjoint(with: additions) else {
            throw MigrationError.incompleteSchema
        }
        let rows = try Row.fetchAll(db, sql: "SELECT id, rating FROM applications ORDER BY id")
        var mapped: [(String, Int?)] = []
        for row in rows {
            let id: String = row["id"]
            let rating: String? = row["rating"]
            mapped.append((id, try legacyScore(for: rating)))
        }
        try db.execute(sql: "ALTER TABLE applications ADD COLUMN match_score INTEGER CHECK (match_score IS NULL OR (typeof(match_score) = 'integer' AND match_score BETWEEN 0 AND 100))")
        try db.execute(sql: "ALTER TABLE applications ADD COLUMN score_origin TEXT CHECK (score_origin IS NULL OR score_origin IN ('legacy_mapped', 'evaluated'))")
        try db.execute(sql: "ALTER TABLE applications ADD COLUMN eligibility TEXT CHECK (eligibility IS NULL OR eligibility IN ('eligible', 'needs_verification', 'excluded'))")
        try db.execute(sql: "ALTER TABLE applications ADD COLUMN rating_policy_version INTEGER CHECK (rating_policy_version IS NULL OR rating_policy_version > 0)")
        try db.execute(sql: "CREATE TRIGGER score_v5_no_legacy_update BEFORE UPDATE OF rating ON applications WHEN NEW.rating IS NOT OLD.rating BEGIN SELECT RAISE(ABORT, 'legacy rating writes disabled'); END")
        try db.execute(sql: "CREATE TRIGGER score_v5_no_legacy_insert BEFORE INSERT ON applications WHEN NEW.rating IS NOT NULL BEGIN SELECT RAISE(ABORT, 'legacy rating writes disabled'); END")
        for (id, score) in mapped {
            try db.execute(sql: "UPDATE applications SET match_score = ?, score_origin = ? WHERE id = ?", arguments: [score, score == nil ? nil : "legacy_mapped", id])
        }
    }

    private static func legacyScore(for rating: String?) throws -> Int? {
        guard let rating else { return nil }
        switch rating {
        case "A+": return 95
        case "A": return 87
        case "A-", "A−": return 82
        case "B+": return 77
        case "B": return 72
        case "B-", "B−": return 67
        case "C": return 55
        default: throw MigrationError.unknownRating(rating)
        }
    }
}
