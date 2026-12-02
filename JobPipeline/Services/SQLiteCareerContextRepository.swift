import CryptoKit
import Foundation
import GRDB

enum SQLiteCareerContextRepositoryError: LocalizedError, Equatable {
    case notInitialized
    case alreadyInitialized
    case staleRevision
    case idempotencyConflict
    case policyAuthorizationRequired
    case invalidData(String)

    var errorDescription: String? {
        switch self {
        case .notInitialized: "Career Context 尚未初始化。"
        case .alreadyInitialized: "Career Context 已初始化，不能覆盖现有资料。"
        case .staleRevision: "Career Context 已被更新，请重新读取后再提交。"
        case .idempotencyConflict: "相同幂等键已用于不同的 Career Context 请求。"
        case .policyAuthorizationRequired: "薪资期望和硬性约束必须获得明确用户授权后才能更新。"
        case let .invalidData(message): "Career Context 数据无效：\(message)"
        }
    }
}

struct CareerContextRepositoryHooks {
    /// Fixture-only failure injection. It executes after the snapshot, event,
    /// and idempotency rows have been staged, while still inside one write
    /// transaction so throwing proves that all three roll back together.
    var beforeCommit: (() throws -> Void)?
}

/// SQLite-only Career Context access. Its raw profile and policy JSON are the
/// authority: patches modify only selected paths in those objects, preserving
/// unknown fields introduced by a later schema or import source.
final class SQLiteCareerContextRepository {
    private static let communicationPolicyKey = "communication_policy"

    private let database: ProjectDatabase
    private let now: () -> Date
    private let hooks: CareerContextRepositoryHooks

    init(
        database: ProjectDatabase,
        now: @escaping () -> Date = Date.init,
        hooks: CareerContextRepositoryHooks = .init()
    ) {
        self.database = database
        self.now = now
        self.hooks = hooks
    }

    func snapshot() throws -> CareerContextSnapshot? {
        try database.queue.read { db in try Self.snapshot(in: db) }
    }

    static func snapshot(in db: Database) throws -> CareerContextSnapshot? {
        guard let row = try Row.fetchOne(db, sql: "SELECT revision, profile_json, policy_json, updated_at FROM career_context WHERE singleton_id = 1") else {
            return nil
        }
        return try decodeSnapshot(row)
    }

    func initialize(
        profile: CandidateProfile = .empty,
        policy: MatchingPolicy = .empty,
        communicationPolicy: CommunicationPolicy = .defaults,
        actor: CareerContextWriteActor = .user
    ) throws -> CareerContextSnapshot {
        try database.queue.write { db in
            if let existing = try Self.snapshot(in: db) { return existing }
            guard policy.autoTriage == .defaults else { throw SQLiteCareerContextRepositoryError.policyAuthorizationRequired }
            try Self.validate(profile: profile, policy: policy)
            let timestamp = Self.timestamp(now())
            let revision = Self.newRevision()
            let profileJSON = try Self.canonicalJSON(profile)
            let policyJSON = try Self.storedPolicyJSON(policy, communicationPolicy: communicationPolicy)
            try db.execute(
                sql: "INSERT INTO career_context (singleton_id, revision, profile_json, policy_json, updated_at) VALUES (1, ?, ?, ?, ?)",
                arguments: [revision, profileJSON, policyJSON, timestamp]
            )
            let eventID = try Self.nextEventID(in: db)
            try Self.insertEvent(
                CareerEvent(id: eventID, revision: revision, type: .initialized, actor: actor, occurredAt: timestamp, changedPaths: []),
                into: db
            )
            try hooks.beforeCommit?()
            return CareerContextSnapshot(revision: revision, profile: profile, policy: policy, communicationPolicy: communicationPolicy, updatedAt: timestamp)
        }
    }

    /// MCP initialization is deliberately separate from the local convenience
    /// initializer above: it adds persistent idempotency and authorization
    /// checks without weakening the existing first-write transaction.
    func initialize(_ request: CareerContextInitializationRequest) throws -> CareerContextInitializationOutcome {
        try database.queue.write { db in
            let fingerprint = try Self.fingerprint(for: request)
            if let row = try Row.fetchOne(db, sql: "SELECT request_fingerprint, outcome_json FROM career_write_requests WHERE idempotency_key = ?", arguments: [request.idempotencyKey]) {
                let storedFingerprint: String = try Self.required(row, "request_fingerprint")
                guard storedFingerprint == fingerprint else { throw SQLiteCareerContextRepositoryError.idempotencyConflict }
                let storedOutcome: String = try Self.required(row, "outcome_json")
                var outcome = try JSONDecoder().decode(CareerContextInitializationOutcome.self, from: Data(storedOutcome.utf8))
                outcome = CareerContextInitializationOutcome(snapshot: outcome.snapshot, eventID: outcome.eventID, idempotentReplay: true)
                return outcome
            }

            guard try Self.snapshot(in: db) == nil else {
                throw SQLiteCareerContextRepositoryError.alreadyInitialized
            }
            guard !request.idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !request.changeReason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SQLiteCareerContextRepositoryError.invalidData("idempotency_key 和 change_reason 不能为空")
            }
            try Self.requirePolicyAuthorization(policy: request.matchingPolicy, authorization: request.policyAuthorization)
            try Self.validate(profile: request.candidateProfile, policy: request.matchingPolicy)

            let timestamp = Self.timestamp(now())
            let revision = Self.newRevision()
            try db.execute(
                sql: "INSERT INTO career_context (singleton_id, revision, profile_json, policy_json, updated_at) VALUES (1, ?, ?, ?, ?)",
                arguments: [revision, try Self.canonicalJSON(request.candidateProfile), try Self.storedPolicyJSON(request.matchingPolicy, communicationPolicy: .defaults), timestamp]
            )
            let eventID = try Self.nextEventID(in: db)
            try Self.insertEvent(
                CareerEvent(id: eventID, revision: revision, type: .initialized, actor: request.actor, occurredAt: timestamp, changedPaths: []),
                into: db
            )
            let snapshot = CareerContextSnapshot(revision: revision, profile: request.candidateProfile, policy: request.matchingPolicy, updatedAt: timestamp)
            let outcome = CareerContextInitializationOutcome(snapshot: snapshot, eventID: eventID, idempotentReplay: false)
            try db.execute(
                sql: "INSERT INTO career_write_requests (idempotency_key, request_fingerprint, outcome_json, created_at) VALUES (?, ?, ?, ?)",
                arguments: [request.idempotencyKey, fingerprint, try Self.storedOutcomeJSON(outcome), timestamp]
            )
            try hooks.beforeCommit?()
            return outcome
        }
    }

    func events() throws -> [CareerEvent] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, revision, type, actor, occurred_at, payload_json FROM career_events ORDER BY occurred_at ASC, id ASC")
                .map(Self.decodeEvent)
        }
    }

    func patch(
        _ request: CareerContextPatchRequest,
        communicationPolicy: CommunicationPolicy? = nil
    ) throws -> CareerContextPatchOutcome {
        if let communicationPolicy {
            guard request.policyAuthorization == .explicitUserApproval else {
                throw SQLiteCareerContextRepositoryError.policyAuthorizationRequired
            }
            guard communicationPolicy.schemaVersion == 1,
                  communicationPolicy.channelOverrides.values.allSatisfy({ (1...9_007_199_254_740_991).contains($0.initialOutreach.maxChars) }) else {
                throw SQLiteCareerContextRepositoryError.invalidData("沟通策略版本或渠道字符上限无效")
            }
        }
        return try database.queue.write { db in
            let fingerprint = try Self.fingerprint(for: request, communicationPolicy: communicationPolicy)
            if let row = try Row.fetchOne(db, sql: "SELECT request_fingerprint, outcome_json FROM career_write_requests WHERE idempotency_key = ?", arguments: [request.idempotencyKey]) {
                let storedFingerprint: String = try Self.required(row, "request_fingerprint")
                guard storedFingerprint == fingerprint else { throw SQLiteCareerContextRepositoryError.idempotencyConflict }
                let storedOutcome: String = try Self.required(row, "outcome_json")
                var outcome = try JSONDecoder().decode(CareerContextPatchOutcome.self, from: Data(storedOutcome.utf8))
                outcome = CareerContextPatchOutcome(snapshot: outcome.snapshot, eventID: outcome.eventID, idempotentReplay: true)
                return outcome
            }

            guard let row = try Row.fetchOne(db, sql: "SELECT revision, profile_json, policy_json, updated_at FROM career_context WHERE singleton_id = 1") else {
                throw SQLiteCareerContextRepositoryError.notInitialized
            }
            let current = try Self.decodeSnapshot(row)
            guard current.revision == request.expectedRevision else { throw SQLiteCareerContextRepositoryError.staleRevision }
            guard !request.idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SQLiteCareerContextRepositoryError.invalidData("idempotency_key 不能为空")
            }

            try Self.requirePolicyAuthorization(for: request)
            let rawProfileJSON: String = try Self.required(row, "profile_json")
            let rawPolicyJSON: String = try Self.required(row, "policy_json")
            var profileObject = try Self.jsonObject(rawJSON: rawProfileJSON)
            var policyObject = try Self.jsonObject(rawJSON: rawPolicyJSON)
            if policyObject["auto_triage"] == nil && request.policyOperations.contains(where: { $0.path.hasPrefix("auto_triage.") }) {
                policyObject["auto_triage"] = try Self.jsonObject(MatchingPolicy.AutoTriage.defaults)
            }
            var changedPaths: [String] = []
            if let communicationPolicy,
               communicationPolicy != current.communicationPolicy || policyObject[Self.communicationPolicyKey] == nil {
                policyObject[Self.communicationPolicyKey] = try Self.jsonObject(communicationPolicy)
                changedPaths.append(Self.communicationPolicyKey)
            }
            try Self.apply(operations: request.profileOperations, allowedPaths: Self.profilePaths, to: &profileObject, changedPaths: &changedPaths)
            try Self.apply(operations: request.policyOperations, allowedPaths: Self.policyPaths, to: &policyObject, changedPaths: &changedPaths)
            try Self.apply(deletions: request.entryDeletions, to: &profileObject, changedPaths: &changedPaths)
            guard !changedPaths.isEmpty else {
                throw SQLiteCareerContextRepositoryError.invalidData("请求没有可写入的 Career Context 变更")
            }

            let profileJSON = try Self.canonicalJSON(object: profileObject)
            let policyJSON = try Self.canonicalJSON(object: policyObject)
            let profile = try JSONDecoder().decode(CandidateProfile.self, from: Data(profileJSON.utf8))
            let policy = try JSONDecoder().decode(MatchingPolicy.self, from: Data(policyJSON.utf8))
            try Self.validate(profile: profile, policy: policy)

            let timestamp = Self.timestamp(now())
            let revision = Self.newRevision()
            try db.execute(
                sql: "UPDATE career_context SET revision = ?, profile_json = ?, policy_json = ?, updated_at = ? WHERE singleton_id = 1 AND revision = ?",
                arguments: [revision, profileJSON, policyJSON, timestamp, current.revision]
            )
            guard db.changesCount == 1 else { throw SQLiteCareerContextRepositoryError.staleRevision }

            let eventID = try Self.nextEventID(in: db)
            let eventType: CareerEventType = request.entryDeletions.isEmpty ? .patched : .entryDeleted
            let event = CareerEvent(id: eventID, revision: revision, type: eventType, actor: request.actor, occurredAt: timestamp, changedPaths: changedPaths.sorted())
            try Self.insertEvent(event, into: db)
            let snapshot = CareerContextSnapshot(
                revision: revision, profile: profile, policy: policy,
                communicationPolicy: communicationPolicy ?? current.communicationPolicy, updatedAt: timestamp
            )
            let outcome = CareerContextPatchOutcome(snapshot: snapshot, eventID: eventID, idempotentReplay: false)
            try db.execute(
                sql: "INSERT INTO career_write_requests (idempotency_key, request_fingerprint, outcome_json, created_at) VALUES (?, ?, ?, ?)",
                arguments: [request.idempotencyKey, fingerprint, try Self.storedOutcomeJSON(outcome), timestamp]
            )
            try hooks.beforeCommit?()
            return outcome
        }
    }

    nonisolated private static func decodeSnapshot(_ row: Row) throws -> CareerContextSnapshot {
        let revision: String = try required(row, "revision")
        let profileJSON: String = try required(row, "profile_json")
        let policyJSON: String = try required(row, "policy_json")
        let updatedAt: String = try required(row, "updated_at")
        do {
            let storedCommunicationPolicy: StoredCommunicationPolicy = try decodeJSON(policyJSON)
            return CareerContextSnapshot(
                revision: revision,
                profile: try JSONDecoder().decode(CandidateProfile.self, from: Data(profileJSON.utf8)),
                policy: try decodeJSON(policyJSON),
                communicationPolicy: storedCommunicationPolicy.communicationPolicy ?? .defaults,
                updatedAt: updatedAt
            )
        } catch {
            throw ProjectDatabaseError.invalidDatabase("career_context JSON 无法解析：\(error.localizedDescription)")
        }
    }

    nonisolated private static func decodeEvent(_ row: Row) throws -> CareerEvent {
        let typeValue: String = try required(row, "type")
        let actorValue: String = try required(row, "actor")
        guard let type = CareerEventType(rawValue: typeValue), let actor = CareerContextWriteActor(rawValue: actorValue) else {
            throw ProjectDatabaseError.invalidDatabase("career_events 枚举字段无效")
        }
        let payload: [String: [String]] = try decodeJSON(try required(row, "payload_json"))
        return CareerEvent(
            id: try required(row, "id"), revision: try required(row, "revision"), type: type, actor: actor,
            occurredAt: try required(row, "occurred_at"), changedPaths: payload["changed_paths"] ?? []
        )
    }

    private static func insertEvent(_ event: CareerEvent, into db: Database) throws {
        let payload = try canonicalJSON(["changed_paths": event.changedPaths])
        try db.execute(
            sql: "INSERT INTO career_events (id, context_id, revision, type, actor, occurred_at, payload_json) VALUES (?, 1, ?, ?, ?, ?, ?)",
            arguments: [event.id, event.revision, event.type.rawValue, event.actor.rawValue, event.occurredAt, payload]
        )
    }

    private static func apply(
        operations: [CareerContextPatchOperation],
        allowedPaths: Set<String>,
        to object: inout [String: Any],
        changedPaths: inout [String]
    ) throws {
        for operation in operations {
            guard allowedPaths.contains(operation.path) else {
                throw SQLiteCareerContextRepositoryError.invalidData("不允许更新字段：\(operation.path)")
            }
            switch (operation.path, operation.value) {
            case ("auto_triage.enabled", .boolean), ("auto_triage.dismiss_below_score", .integer(0...100)):
                break
            case ("auto_triage.enabled", _), ("auto_triage.dismiss_below_score", _):
                throw SQLiteCareerContextRepositoryError.invalidData("Auto-Triage 启用状态必须为布尔值，阈值必须为 0–100 的整数")
            default:
                break
            }
            let replacement = try jsonValue(for: operation.value)
            if !equalJSON(Self.value(at: operation.path, in: object), replacement) {
                set(replacement, at: operation.path, in: &object)
                changedPaths.append(operation.path)
            }
        }
    }

    private static func apply(
        deletions: [CareerContextEntryDeletion],
        to profile: inout [String: Any],
        changedPaths: inout [String]
    ) throws {
        for deletion in deletions {
            guard !deletion.entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  var entries = profile[deletion.collection.rawValue] as? [[String: Any]] else {
                throw SQLiteCareerContextRepositoryError.invalidData("待删除 Career 条目无效")
            }
            let originalCount = entries.count
            entries.removeAll { ($0["id"] as? String) == deletion.entryID }
            guard entries.count + 1 == originalCount else {
                throw SQLiteCareerContextRepositoryError.invalidData("未找到待删除 Career 条目：\(deletion.entryID)")
            }
            profile[deletion.collection.rawValue] = entries
            changedPaths.append("\(deletion.collection.rawValue).\(deletion.entryID)")
        }
    }

    private static func requirePolicyAuthorization(for request: CareerContextPatchRequest) throws {
        guard request.policyAuthorization != .explicitUserApproval else { return }
        let protectedPaths: Set<String> = ["salary_expectation", "hard_constraints", "auto_triage.dismiss_below_score"]
        if request.policyOperations.contains(where: {
            protectedPaths.contains($0.path) || ($0.path == "auto_triage.enabled" && $0.value == .boolean(true))
        }) {
            throw SQLiteCareerContextRepositoryError.policyAuthorizationRequired
        }
    }

    private static func requirePolicyAuthorization(
        policy: MatchingPolicy,
        authorization: CareerPolicyAuthorization
    ) throws {
        guard (policy.salaryExpectation == nil && policy.hardConstraints.isEmpty && policy.autoTriage == .defaults) || authorization == .explicitUserApproval else {
            throw SQLiteCareerContextRepositoryError.policyAuthorizationRequired
        }
    }

    private static func validate(profile: CandidateProfile, policy: MatchingPolicy) throws {
        let collections = [profile.education, profile.workExperience, profile.projects, profile.skills, profile.languages]
        for entries in collections {
            let ids = entries.map(\.id)
            guard ids.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }), Set(ids).count == ids.count,
                  entries.allSatisfy({ !$0.source.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw SQLiteCareerContextRepositoryError.invalidData("Career Profile 条目必须具有唯一稳定 ID 与信息来源")
            }
        }
        guard (0...100).contains(policy.autoTriage.dismissBelowScore) else {
            throw SQLiteCareerContextRepositoryError.invalidData("Auto-Triage 阈值必须为 0–100 的整数")
        }
        let criteriaIDs = policy.ratingCriteria.map(\.id)
        guard criteriaIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }), Set(criteriaIDs).count == criteriaIDs.count else {
            throw SQLiteCareerContextRepositoryError.invalidData("评级标准必须具有唯一稳定 ID")
        }
    }

    private static func nextEventID(in db: Database) throws -> String {
        let ids = try String.fetchAll(db, sql: "SELECT id FROM career_events")
        let highest = ids.compactMap { value -> Int? in
            guard value.hasPrefix("career_evt_"), let number = Int(value.dropFirst("career_evt_".count)) else { return nil }
            return number
        }.max() ?? 0
        return String(format: "career_evt_%04d", highest + 1)
    }

    private static func newRevision() -> String { "career_rev_" + UUID().uuidString.lowercased() }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func fingerprint(for request: CareerContextPatchRequest, communicationPolicy: CommunicationPolicy?) throws -> String {
        let data: Data
        if let communicationPolicy {
            var object = try jsonObject(request)
            object[communicationPolicyKey] = try jsonObject(communicationPolicy)
            data = Data(try canonicalJSON(object: object).utf8)
        } else {
            data = try JSONEncoder.sorted.encode(request)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func fingerprint(for request: CareerContextInitializationRequest) throws -> String {
        // Encode default policies the same way as pre-Auto-Triage initialization requests.
        let encoder = JSONEncoder.sorted
        encoder.userInfo[MatchingPolicy.legacyFingerprintKey] = true
        let data = try encoder.encode(request)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated struct StoredCommunicationPolicy: Decodable {
        let communicationPolicy: CommunicationPolicy?

        enum CodingKeys: String, CodingKey {
            case communicationPolicy = "communication_policy"
        }
    }

    /// Reuse the policy storage column while keeping the two policy models independent.
    private static func storedPolicyJSON(_ policy: MatchingPolicy, communicationPolicy: CommunicationPolicy) throws -> String {
        var object = try jsonObject(policy)
        object[communicationPolicyKey] = try jsonObject(communicationPolicy)
        return try canonicalJSON(object: object)
    }

    private static func storedOutcomeJSON<T: Encodable>(_ outcome: T) throws -> String {
        let encoder = JSONEncoder.sorted
        encoder.userInfo[CareerContextSnapshot.persistCommunicationPolicy] = true
        return String(decoding: try encoder.encode(outcome), as: UTF8.self)
    }

    private static func canonicalJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder.sorted.encode(value), as: UTF8.self)
    }

    private static func canonicalJSON(object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw SQLiteCareerContextRepositoryError.invalidData("Career Context JSON 对象无效")
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private static func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder.sorted.encode(value)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SQLiteCareerContextRepositoryError.invalidData("Career Context JSON 必须为对象")
        }
        return object
    }

    private static func jsonObject(rawJSON: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any] else {
            throw SQLiteCareerContextRepositoryError.invalidData("Career Context JSON 必须为对象")
        }
        return object
    }

    private static func jsonValue(for value: CareerContextPatchValue) throws -> Any {
        switch value {
        case let .string(value): return value
        case let .strings(value): return value
        case let .entries(value): return try JSONSerialization.jsonObject(with: JSONEncoder.sorted.encode(value))
        case let .criteria(value): return try JSONSerialization.jsonObject(with: JSONEncoder.sorted.encode(value))
        case let .boolean(value): return value
        case let .integer(value): return value
        case .null: return NSNull()
        }
    }

    private static func value(at path: String, in object: [String: Any]) -> Any? {
        let components = path.split(separator: ".").map(String.init)
        guard let first = components.first else { return nil }
        var current: Any? = object[first]
        for component in components.dropFirst() {
            current = (current as? [String: Any])?[component]
        }
        return current
    }

    private static func set(_ value: Any, at path: String, in object: inout [String: Any]) {
        let components = path.split(separator: ".").map(String.init)
        guard let first = components.first else { return }
        guard components.count > 1 else { object[first] = value; return }
        var child = object[first] as? [String: Any] ?? [:]
        set(value, at: components.dropFirst().joined(separator: "."), in: &child)
        object[first] = child
    }

    private static func equalJSON(_ lhs: Any?, _ rhs: Any) -> Bool {
        (lhs as? NSObject)?.isEqual(rhs) ?? false
    }

    nonisolated private static func decodeJSON<T: Decodable>(_ string: String) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: Data(string.utf8))
        } catch {
            throw ProjectDatabaseError.invalidDatabase("Career Context JSON 无法解析：\(error.localizedDescription)")
        }
    }

    nonisolated private static func required<T: DatabaseValueConvertible>(_ row: Row, _ column: String) throws -> T {
        guard let value: T = row[column] else {
            throw ProjectDatabaseError.invalidDatabase("列 \(column) 为 NULL 或类型不正确")
        }
        return value
    }

    private static let profilePaths: Set<String> = [
        "basics.full_name", "basics.location", "basics.current_title", "career_summary",
        "education", "work_experience", "projects", "skills", "languages",
    ]
    private static let policyPaths: Set<String> = [
        "target_locations", "target_roles", "salary_expectation", "hard_constraints", "preferences", "rating_criteria",
        "auto_triage.enabled", "auto_triage.dismiss_below_score",
    ]
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
