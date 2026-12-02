import Foundation

nonisolated struct JobEvent: Codable, Identifiable, Hashable {
    let id: String
    let applicationID: String
    let date: String
    let type: String
    let detail: String?
    let source: String

    enum CodingKeys: String, CodingKey {
        case id, date, type, detail, source
        case applicationID = "application_id"
    }
}
