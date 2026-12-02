import Foundation

enum ProjectError: LocalizedError, Equatable {
    case invalidProject(missing: [String])
    case jsonlDecoding(file: String, line: Int, description: String)
    case unreadableFile(String)
    case inaccessibleProject
    case workspaceUnavailable
    case storageConfiguration(String)

    var errorDescription: String? {
        switch self {
        case .invalidProject:
            return String(localized: "error.project.invalid")
        case let .jsonlDecoding(file, line, _):
            return String(localized: "error.project.jsonlLine", defaultValue: "Could not parse \(file) at line \(line).")
        case let .unreadableFile(file):
            return String(localized: "error.project.unreadableFile", defaultValue: "Could not read \(file).")
        case .inaccessibleProject:
            return String(localized: "error.project.inaccessible")
        case .workspaceUnavailable:
            return String(localized: "workspace.unavailable", defaultValue: "The workspace is unavailable. Restore it at its original location or reopen it in JobPipeline.")
        case let .storageConfiguration(message):
            return String(localized: "error.project.storage", defaultValue: "Invalid project storage configuration: \(message)")
        }
    }

    var recoveryDescription: String? {
        switch self {
        case let .invalidProject(missing):
            return String(localized: "error.project.missingFiles") + "\n" + missing.map { "• \($0)" }.joined(separator: "\n")
        case let .jsonlDecoding(_, _, description):
            return description
        case .unreadableFile, .inaccessibleProject, .workspaceUnavailable, .storageConfiguration:
            return nil
        }
    }
}
