import Foundation

@main
struct MigrationProjectLoaderCheck {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected migrated project path.") }
        let project = try ProjectLoader().load(rootURL: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        guard project.applications.count == 2, project.events.count == 2 else {
            throw CheckFailure("Unexpected migrated project counts.")
        }
        guard let application = project.applications.first(where: { $0.id == "app_1001" }),
              application.postingOrigin == "legacy_import",
              application.posting.job.title == "解决方案工程师",
              application.assessment.notes == "保留原始备注\n第二行",
              application.tracking.lastUpdated == "2026-05-06" else {
            throw CheckFailure("Migrated field mapping did not decode as expected.")
        }
        print("Migrated v2 project loads successfully")
    }
}

private struct CheckFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
