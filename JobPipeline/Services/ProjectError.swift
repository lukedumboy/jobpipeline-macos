import Foundation

enum ProjectError: LocalizedError, Equatable {
    case invalidProject(missing: [String])
    case jsonlDecoding(file: String, line: Int, description: String)
    case unreadableFile(String)
    case inaccessibleProject

    var errorDescription: String? {
        switch self {
        case .invalidProject:
            return "这个目录不是有效的 Job Pipeline 项目。"
        case let .jsonlDecoding(file, line, _):
            return "\(file) 第 \(line) 行无法解析。"
        case let .unreadableFile(file):
            return "无法读取 \(file)。"
        case .inaccessibleProject:
            return "上次使用的项目目录无法访问，请重新选择。"
        }
    }

    var recoveryDescription: String? {
        switch self {
        case let .invalidProject(missing):
            return "缺少：\n" + missing.map { "• \($0)" }.joined(separator: "\n")
        case let .jsonlDecoding(_, _, description):
            return description
        case .unreadableFile, .inaccessibleProject:
            return nil
        }
    }
}
