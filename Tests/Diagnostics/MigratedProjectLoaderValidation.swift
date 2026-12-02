import Foundation

@main
struct MigratedProjectLoaderValidation {
    static func main() throws {
        guard CommandLine.arguments.count == 4,
              let expectedApplications = Int(CommandLine.arguments[2]),
              let expectedEvents = Int(CommandLine.arguments[3]) else {
            throw ValidationFailure("Expected project path, application count, and event count.")
        }
        let project = try ProjectLoader().load(rootURL: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        guard project.applications.count == expectedApplications, project.events.count == expectedEvents else {
            throw ValidationFailure("ProjectLoader count mismatch.")
        }
        print("ProjectLoader validated \(project.applications.count) applications and \(project.events.count) events")
    }
}

private struct ValidationFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
