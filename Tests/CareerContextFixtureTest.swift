import Foundation
import GRDB

@main
struct CareerContextFixtureTest {
    private static func verifyCareerDocumentBridgeMarkdown() throws {
        struct Callback: Decodable {
            struct Result: Decodable {
                struct Document: Decodable { let markdown: String }
                let document: Document
            }
            let requestId: String
            let ok: Bool
            let result: Result
        }

        let markdown = "\u{FEFF}# Test Candidate\r\n\r\n- Go\r\n- 中文测试  \r\n"
        let escaped = markdown.replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        for (type, payload) in [
            ("create_career_document", #"{"markdown":"\#(escaped)"}"#),
            ("update_career_document", #"{"patch":{"markdown":"\#(escaped)"}}"#),
        ] {
            let json = #"{"requestId":"fixture","type":"\#(type)","deadlineMs":42,"payload":\#(payload)}"#
            let request = try JSONDecoder().decode(CareerDocumentBridgeRequest.self, from: Data(json.utf8))
            let body = try requireMarkdown(request.payload?.markdown ?? request.payload?.patch?.markdown)
            try require(body.utf8.elementsEqual(markdown.utf8), "Bridge request altered Markdown UTF-8.")

            let summary = CareerDocumentSummary(id: "fixture", title: "Fixture", revision: "rev", updatedAt: "date")
            let result = CareerDocumentMCPResponse(project_id: "fixture", document: .init(summary, markdown: body))
            let encoded = try JSONEncoder().encode(CareerDocumentBridgeResult(requestId: request.requestId, result: result))
            let callback = try JSONDecoder().decode(Callback.self, from: encoded)
            try require(callback.ok && callback.requestId == "fixture", "Bridge callback envelope changed.")
            try require(callback.result.document.markdown.utf8.elementsEqual(markdown.utf8), "Bridge response altered Markdown UTF-8.")
        }
    }

    private static func requireMarkdown(_ value: String?) throws -> String {
        try require(value != nil, "Bridge request did not decode Markdown.")
        return value ?? ""
    }

    static func main() throws {
        try verifyV1UpgradePreservesExistingRows()
        try verifyReadOnlyV1Compatibility()
        try verifyMigrationFailurePreservesExistingRows()
        try verifyMCPInitialization()
        try verifyCareerDocumentBridgeMarkdown()

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try ProjectDatabase(url: url, createIfMissing: true)
        try database.migrate()
        try database.migrate() // Repeated migrations must be harmless.
        let repository = SQLiteCareerContextRepository(database: database, now: fixedNow)
        try require(try repository.snapshot() == nil, "Empty database unexpectedly contains Career Context.")

        let initialized = try repository.initialize(profile: profile(), policy: policy())
        try require(initialized.profile.skills.count == 1, "Career Context initialization lost profile entries.")
        try require(initialized.communicationPolicy == .defaults, "New Career Context lost the default communication policy.")
        try database.queue.read { db in
            let raw = try String.fetchOne(db, sql: "SELECT policy_json FROM career_context")!
            let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            let communication = object["communication_policy"] as? [String: Any]
            let channels = communication?["channel_overrides"] as? [String: [String: [String: Any]]]
            try require(communication?["schema_version"] as? Int == 1 &&
                        channels?["boss"]?["initial_outreach"]?["max_chars"] as? Int == 180,
                        "Default communication policy JSON does not match the persistence schema.")
        }
        try require(try repository.events().count == 1, "Initialization did not write an audit event.")
        try require((try SQLiteProjectLoader().load(projectRootURL: FileManager.default.temporaryDirectory, database: database)).careerContext?.revision == initialized.revision, "SQLiteProjectLoader did not expose Career Context.")
        try verifyReadService(snapshot: initialized, rootURL: FileManager.default.temporaryDirectory, database: database)

        try injectUnknownProfileField(database: database)
        let patch = request(
            revision: initialized.revision,
            key: "career-patch-1",
            profile: [.init(path: "career_summary", value: .string("专注企业软件交付与客户成功。"))],
            policy: [.init(path: "preferences", value: .strings(["混合办公", "成长型团队"]))]
        )
        let bridgeJSON = #"{"expected_revision":"career-rev","idempotency_key":"bridge-key","actor":"ai","policy_authorization":"none","profile_operations":[{"path":"basics.location","value":{"type":"string","string":"上海"}}],"policy_operations":[],"entry_deletions":[],"change_reason":"user approved"}"#
        let decodedPatch = try JSONDecoder().decode(CareerContextPatchRequest.self, from: Data(bridgeJSON.utf8))
        try require(decodedPatch.changeReason == "user approved" && decodedPatch.profileOperations.count == 1, "Bridge patch decoding lost fields.")
        let patched = try repository.patch(patch)
        try require(patched.snapshot.profile.careerSummary == "专注企业软件交付与客户成功。", "Profile incremental patch did not persist.")
        try require(patched.snapshot.policy.preferences == ["混合办公", "成长型团队"], "Policy incremental patch did not persist.")
        try require(rawProfile(database).contains("future_profile_field"), "Unknown profile field was lost during patch.")
        try require(try repository.patch(patch).idempotentReplay, "Identical idempotency retry was not replayed.")

        var changedReason = patch
        changedReason.changeReason = "different request"
        do {
            _ = try repository.patch(changedReason)
            throw Failure("Different change reason reused an idempotency key.")
        } catch SQLiteCareerContextRepositoryError.idempotencyConflict { }

        do {
            _ = try repository.patch(request(revision: patched.snapshot.revision, key: "career-patch-1", profile: [.init(path: "career_summary", value: .string("different"))]))
            throw Failure("Different request reused an idempotency key.")
        } catch SQLiteCareerContextRepositoryError.idempotencyConflict { }

        do {
            _ = try repository.patch(request(revision: initialized.revision, key: "career-stale", profile: [.init(path: "career_summary", value: .string("stale"))]))
            throw Failure("Stale Career Context revision was accepted.")
        } catch SQLiteCareerContextRepositoryError.staleRevision { }

        do {
            _ = try repository.patch(request(
                revision: patched.snapshot.revision,
                key: "career-salary-without-consent",
                policy: [.init(path: "salary_expectation", value: .string("30-40K"))]
            ))
            throw Failure("Salary expectation changed without explicit authorization.")
        } catch SQLiteCareerContextRepositoryError.policyAuthorizationRequired { }

        let protectedPolicyUpdate = try repository.patch(request(
            revision: patched.snapshot.revision,
            key: "career-policy-with-consent",
            policy: [
                .init(path: "salary_expectation", value: .string("30-40K")),
                .init(path: "hard_constraints", value: .strings(["不接受长期异地驻场"])),
            ],
            authorization: .explicitUserApproval
        ))
        try require(protectedPolicyUpdate.snapshot.policy.salaryExpectation == "30-40K", "Authorized salary update did not persist.")
        try require(protectedPolicyUpdate.snapshot.policy.hardConstraints == ["不接受长期异地驻场"], "Authorized hard-constraint update did not persist.")

        let deleted = try repository.patch(request(
            revision: protectedPolicyUpdate.snapshot.revision,
            key: "career-delete-skill",
            deletions: [.init(collection: .skills, entryID: "skill_swift")]
        ))
        try require(deleted.snapshot.profile.skills.isEmpty, "Career entry deletion did not persist.")
        try require((try repository.events()).last?.type == .entryDeleted, "Entry deletion did not produce its audit event.")

        let eventCountBeforeFailure = try repository.events().count
        let failing = SQLiteCareerContextRepository(
            database: database,
            now: fixedNow,
            hooks: .init(beforeCommit: { throw Failure("injected transaction failure") })
        )
        do {
            _ = try failing.patch(request(
                revision: deleted.snapshot.revision,
                key: "career-rollback",
                profile: [.init(path: "basics.location", value: .string("上海"))]
            ))
            throw Failure("Injected transaction failure was accepted.")
        } catch is Failure { }
        try require((try repository.snapshot())?.revision == deleted.snapshot.revision, "Failed patch changed snapshot.")
        try require(try repository.events().count == eventCountBeforeFailure, "Failed patch wrote an audit event.")
        try database.queue.read { db in
            try require((try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM career_write_requests WHERE idempotency_key = 'career-rollback'")) == 0, "Failed patch wrote an idempotency record.")
        }

        let triageSnapshot = try verifyAutoTriage(database: database, repository: repository, original: deleted.snapshot)
        let communicationSnapshot = try verifyCommunicationPolicy(database: database, repository: repository, original: triageSnapshot)
        try database.checkIntegrity()
        try database.close()
        let reopened = try ProjectDatabase(url: url, createIfMissing: false)
        defer { try? reopened.close() }
        try reopened.migrate()
        let reopenedSnapshot = try SQLiteCareerContextRepository(database: reopened, now: fixedNow).snapshot()
        try require(reopenedSnapshot == communicationSnapshot, "Career Context changed after reopen.")
        print("Career Context fixture tests passed")
    }

    private static func verifyCommunicationPolicy(database: ProjectDatabase, repository: SQLiteCareerContextRepository,
                                                  original: CareerContextSnapshot) throws -> CareerContextSnapshot {
        // Simulate a database and an outcome written before communication_policy existed.
        try database.queue.write { db in
            let raw = try String.fetchOne(db, sql: "SELECT policy_json FROM career_context")!
            var object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            object.removeValue(forKey: "communication_policy")
            let legacy = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            try db.execute(sql: "UPDATE career_context SET policy_json = ?", arguments: [legacy])
        }
        try require(try repository.snapshot() == original, "Legacy database did not supply default communication policy.")
        let legacySnapshot = try JSONEncoder().encode(original)
        let legacyObject = try JSONSerialization.jsonObject(with: legacySnapshot) as! [String: Any]
        try require(legacyObject["communication_policy"] == nil, "Existing Bridge snapshot changed shape.")
        try require(try JSONDecoder().decode(CareerContextSnapshot.self, from: legacySnapshot) == original,
                    "Legacy outcomes did not supply default communication policy.")

        var custom = CommunicationPolicy.defaults
        custom.channelOverrides["boss"] = .init(initialOutreach: .init(maxChars: 160, defaultSalutation: "你好"))
        do {
            _ = try repository.patch(request(revision: original.revision, key: "communication-unapproved"), communicationPolicy: custom)
            throw Failure("Communication Policy accepted a write without explicit approval.")
        } catch SQLiteCareerContextRepositoryError.policyAuthorizationRequired { }
        let edit = request(revision: original.revision, key: "communication-edit", authorization: .explicitUserApproval)
        let updated = try repository.patch(edit, communicationPolicy: custom)
        try require(updated.snapshot.communicationPolicy == custom &&
                    updated.snapshot.profile == original.profile && updated.snapshot.policy == original.policy &&
                    updated.snapshot.revision != original.revision, "Communication edit affected unrelated data or failed to advance revision.")
        try require((try repository.events()).last?.changedPaths == ["communication_policy"], "Communication edit lost its audit event.")
        try require(try repository.snapshot() == updated.snapshot, "Communication edit did not persist.")
        let project = try SQLiteProjectLoader().load(projectRootURL: FileManager.default.temporaryDirectory, database: database)
        let read = try CareerContextReadService().context(project: project, database: database)
        let readJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(read)) as! [String: Any]
        try require(read.communicationPolicy == custom && readJSON["communication_policy"] != nil,
                    "MCP read projection omitted persisted Communication Policy.")
        let replay = try repository.patch(edit, communicationPolicy: custom)
        try require(replay.idempotentReplay && replay.snapshot == updated.snapshot, "Communication edit replay lost its original snapshot.")
        do {
            _ = try repository.patch(edit, communicationPolicy: .defaults)
            throw Failure("A different communication policy reused the same idempotency key.")
        } catch SQLiteCareerContextRepositoryError.idempotencyConflict { }
        do {
            _ = try repository.patch(request(revision: original.revision, key: "communication-stale", authorization: .explicitUserApproval), communicationPolicy: .defaults)
            throw Failure("Communication edit accepted a stale revision.")
        } catch SQLiteCareerContextRepositoryError.staleRevision { }

        let profileEdit = try repository.patch(request(
            revision: updated.snapshot.revision, key: "communication-preserve",
            profile: [.init(path: "career_summary", value: .string("Profile-only edit"))]
        ))
        try require(profileEdit.snapshot.communicationPolicy == custom &&
                    (try repository.snapshot())?.communicationPolicy == custom, "Profile edit lost persisted communication policy.")
        return profileEdit.snapshot
    }

    private static func verifyAutoTriage(database: ProjectDatabase, repository: SQLiteCareerContextRepository,
                                         original: CareerContextSnapshot) throws -> CareerContextSnapshot {
        try database.queue.write { db in
            let raw = try String.fetchOne(db, sql: "SELECT policy_json FROM career_context")!
            var object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            object.removeValue(forKey: "auto_triage")
            object["future_policy_key"] = "preserve"
            let legacy = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            try db.execute(sql: "UPDATE career_context SET policy_json = ?", arguments: [legacy])
        }
        let legacy = try repository.snapshot()
        try require(legacy?.policy.autoTriage == .init(enabled: false, dismissBelowScore: 70), "Legacy policy did not default Auto-Triage.")
        let enableJSON = #"{"path":"auto_triage.enabled","value":{"type":"boolean","boolean":true}}"#
        let enable = try JSONDecoder().decode(CareerContextPatchOperation.self, from: Data(enableJSON.utf8))
        let thresholdJSON = #"{"path":"auto_triage.dismiss_below_score","value":{"type":"integer","integer":82}}"#
        let threshold = try JSONDecoder().decode(CareerContextPatchOperation.self, from: Data(thresholdJSON.utf8))
        for (index, operation) in [enable, threshold].enumerated() {
            do {
                _ = try repository.patch(request(revision: original.revision, key: "triage-denied-\(index)", policy: [operation]))
                throw Failure("Auto-Triage changed without approval.")
            } catch SQLiteCareerContextRepositoryError.policyAuthorizationRequired { }
        }
        let enabled = try repository.patch(request(revision: original.revision, key: "triage-enable", policy: [enable], authorization: .explicitUserApproval))
        try require(enabled.snapshot.policy.autoTriage == .init(enabled: true, dismissBelowScore: 70), "Enabling Auto-Triage erased its default threshold.")
        try database.queue.write { db in
            let raw = try String.fetchOne(db, sql: "SELECT policy_json FROM career_context")!
            var object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            var autoTriage = object["auto_triage"] as! [String: Any]
            autoTriage["future_nested_key"] = true
            object["auto_triage"] = autoTriage
            let updated = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            try db.execute(sql: "UPDATE career_context SET policy_json = ?", arguments: [updated])
        }
        for score in [-1, 101] {
            do {
                _ = try repository.patch(request(revision: enabled.snapshot.revision, key: "triage-invalid-\(score)",
                    policy: [.init(path: threshold.path, value: .integer(score))], authorization: .explicitUserApproval))
                throw Failure("Invalid Auto-Triage threshold was accepted.")
            } catch SQLiteCareerContextRepositoryError.invalidData { }
        }
        let changed = try repository.patch(request(revision: enabled.snapshot.revision, key: "triage-threshold", policy: [threshold], authorization: .explicitUserApproval))
        try require(changed.snapshot.policy.autoTriage == .init(enabled: true, dismissBelowScore: 82), "Auto-Triage threshold did not persist.")
        let disabled = try repository.patch(request(revision: changed.snapshot.revision, key: "triage-disable",
            policy: [.init(path: enable.path, value: .boolean(false))]))
        try require(disabled.snapshot.policy.autoTriage == .init(enabled: false, dismissBelowScore: 82), "Disabling Auto-Triage erased the configured threshold.")
        try require(disabled.snapshot.policy.preferences == original.policy.preferences && disabled.snapshot.policy.hardConstraints == original.policy.hardConstraints,
                    "Auto-Triage patch altered the rest of the policy.")
        let raw = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT policy_json FROM career_context")! }
        try require(raw.contains("future_policy_key") && raw.contains("future_nested_key"), "Auto-Triage patch lost unknown fields.")
        let audit = try repository.events().suffix(3).map(\.changedPaths)
        try require(audit == [[enable.path], [threshold.path], [enable.path]], "Auto-Triage patches did not audit their field paths.")
        let wire = String(decoding: try JSONEncoder().encode(disabled.snapshot.policy), as: UTF8.self)
        try require(wire.contains(#""auto_triage""#) && wire.contains(#""dismiss_below_score":82"#), "Auto-Triage response did not use the MCP field names.")
        return disabled.snapshot
    }

    private static func verifyV1UpgradePreservesExistingRows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-v1-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try ProjectDatabase(url: url, createIfMissing: true)
        try DatabaseMigrations.makeMigrator().migrate(database.queue, upTo: "v1")
        let fixtureURL = URL(fileURLWithPath: "Tests/Fixtures/ApplicationSchemaV2Project/data/applications.jsonl")
        let firstLine = try String(contentsOf: fixtureURL, encoding: .utf8).split(separator: "\n").first!
        let record = try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as! [String: Any]
        var posting = record["posting"] as! [String: Any]
        posting["future"] = true
        let postingJSON = String(decoding: try JSONSerialization.data(withJSONObject: posting), as: UTF8.self)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO applications (id, schema_version, posting_origin, posting_json, status, priority) VALUES ('app_legacy', '2.0', 'fixture', ?, 'applied', 'medium')", arguments: [postingJSON])
            try db.execute(sql: "INSERT INTO inbox_items (id, schema_version, capture_source, captured_at, collection_status, posting_json) VALUES ('inbox_legacy', '1.0', 'safari_dom', '2026-11-20T03:46:32Z', 'collected', ?)", arguments: [postingJSON])
        }
        let readOnly = try ProjectDatabase.openExisting(url: url, writable: false)
        try require(readOnly.isReadOnly, "Read-only v1 project was not opened read-only.")
        let readOnlyHasCareerTable = try readOnly.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'career_context')") ?? false
        }
        try require(!readOnlyHasCareerTable, "Read-only open unexpectedly migrated v1 project.")
        try readOnly.close()

        try database.close()
        let upgraded = try ProjectDatabase.openExisting(url: url, writable: true)
        try upgraded.queue.read { db in
            try require(try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = 'app_legacy'")?.contains("future") == true, "v2 migration modified Application data.")
            try require(try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = 'inbox_legacy'")?.contains("future") == true, "v2 migration modified Inbox data.")
            try require(try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'career_context')") == true, "v2 migration did not create Career Context table.")
        }
        try upgraded.close()
        let reopened = try ProjectDatabase.openExisting(url: url, writable: true)
        let reopenedHasCareerTable = try reopened.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'career_context')") ?? false
        }
        try require(reopenedHasCareerTable, "Repeated v2 open changed migration state.")
        try reopened.close()
    }

    private static func verifyMCPInitialization() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-initialize-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try ProjectDatabase(url: url, createIfMissing: true)
        try database.migrate()
        let repository = SQLiteCareerContextRepository(database: database, now: fixedNow)
        let request = initializationRequest(key: "career-initialize")
        let created = try repository.initialize(request)
        try require(!created.idempotentReplay, "Initial Career Context request was incorrectly reported as replayed.")
        try require((try repository.events()).map(\.type) == [.initialized], "Initialization did not write exactly one initialized event.")
        try database.close()
        let reopened = try ProjectDatabase(url: url, createIfMissing: false)
        defer { try? reopened.close() }
        let reopenedRepository = SQLiteCareerContextRepository(database: reopened, now: fixedNow)
        try require((try reopenedRepository.initialize(request)).idempotentReplay, "Identical initialization retry did not replay persistently across database reopen.")

        do {
            _ = try reopenedRepository.initialize(initializationRequest(key: "career-initialize", reason: "different request"))
            throw Failure("Different initialization request reused an idempotency key.")
        } catch SQLiteCareerContextRepositoryError.idempotencyConflict { }
        do {
            _ = try reopenedRepository.initialize(initializationRequest(key: "career-initialize-second"))
            throw Failure("Second initialization overwrote Career Context.")
        } catch SQLiteCareerContextRepositoryError.alreadyInitialized { }

        let unauthorizedURL = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-unauthorized-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: unauthorizedURL) }
        let unauthorizedDatabase = try ProjectDatabase(url: unauthorizedURL, createIfMissing: true)
        defer { try? unauthorizedDatabase.close() }
        try unauthorizedDatabase.migrate()
        let unauthorizedRepository = SQLiteCareerContextRepository(database: unauthorizedDatabase, now: fixedNow)
        var protectedPolicy = policy()
        protectedPolicy = .init(targetLocations: protectedPolicy.targetLocations, targetRoles: protectedPolicy.targetRoles, salaryExpectation: "30-40K", hardConstraints: ["不接受长期异地驻场"], preferences: protectedPolicy.preferences, ratingCriteria: protectedPolicy.ratingCriteria)
        do {
            _ = try unauthorizedRepository.initialize(initializationRequest(key: "career-unauthorized", policy: protectedPolicy))
            throw Failure("Sensitive initialization policy was accepted without explicit authorization.")
        } catch SQLiteCareerContextRepositoryError.policyAuthorizationRequired { }
        try require(try unauthorizedRepository.snapshot() == nil, "Unauthorized initialization left a Career Context snapshot.")
        try require(try unauthorizedRepository.events().isEmpty, "Unauthorized initialization left an audit event.")

        let failingURL = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-initialize-failure-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: failingURL) }
        let failingDatabase = try ProjectDatabase(url: failingURL, createIfMissing: true)
        defer { try? failingDatabase.close() }
        try failingDatabase.migrate()
        let failingRepository = SQLiteCareerContextRepository(database: failingDatabase, now: fixedNow, hooks: .init(beforeCommit: { throw Failure("injected initialization failure") }))
        do {
            _ = try failingRepository.initialize(initializationRequest(key: "career-init-rollback"))
            throw Failure("Injected initialization failure was accepted.")
        } catch is Failure { }
        try require(try failingRepository.snapshot() == nil, "Failed initialization left a snapshot.")
        try require(try failingRepository.events().isEmpty, "Failed initialization left an audit event.")
        try failingDatabase.queue.read { db in
            try require((try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM career_write_requests WHERE idempotency_key = 'career-init-rollback'")) == 0, "Failed initialization left an idempotency record.")
        }
    }

    private static func verifyReadService(snapshot: CareerContextSnapshot, rootURL: URL, database: ProjectDatabase) throws {
        let project = JobProject(rootURL: rootURL, applications: [], events: [], careerContext: snapshot)
        let service = CareerContextReadService()
        let response = try service.context(project: project, database: database)
        try require(response.initialized, "Career Context read response did not report initialized state.")
        try require(response.status == "initialized", "Career Context read response returned an unexpected status.")
        try require(response.revision == snapshot.revision, "Career Context read response changed the revision.")
        try require(response.candidateProfile == snapshot.profile && response.matchingPolicy == snapshot.policy, "Career Context read response changed profile or policy data.")

        do {
            _ = try service.context(project: JobProject(rootURL: rootURL, applications: [], events: []), database: database)
            throw Failure("Uninitialized Career Context was reported as readable.")
        } catch CareerContextReadError.notInitialized { }

        let v1URL = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-v1-read-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: v1URL) }
        let v1Database = try ProjectDatabase(url: v1URL, createIfMissing: true)
        var v1 = DatabaseMigrator()
        v1.registerMigration("v1") { db in
            try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY, posting_json TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE events (id TEXT PRIMARY KEY)")
            try db.execute(sql: "CREATE TABLE inbox_items (id TEXT PRIMARY KEY, posting_json TEXT NOT NULL)")
        }
        try v1.migrate(v1Database.queue)
        do {
            _ = try service.context(project: JobProject(rootURL: rootURL, applications: [], events: []), database: v1Database)
            throw Failure("SQLite v1 project was reported as Career Context capable.")
        } catch CareerContextReadError.migrationRequired { }
        try v1Database.close()
    }

    private static func verifyReadOnlyV1Compatibility() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-readonly-v1-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try ProjectDatabase(url: url, createIfMissing: true)
        try createLoaderCompatibleV1Schema(in: database)
        try database.close()

        let readOnly = try ProjectDatabase.openExisting(url: url, writable: false)
        defer { try? readOnly.close() }
        let project = try SQLiteProjectLoader().load(projectRootURL: FileManager.default.temporaryDirectory, database: readOnly)
        try require(project.careerContext == nil, "Read-only v1 project should load without Career Context.")
        let hasCareerTable = try readOnly.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'career_context')") ?? false
        }
        try require(!hasCareerTable, "Read-only Loader migrated the project.")
    }

    private static func verifyMigrationFailurePreservesExistingRows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-migration-failure-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try ProjectDatabase(url: url, createIfMissing: true)
        var v1 = DatabaseMigrator()
        v1.registerMigration("v1") { db in
            try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY, posting_json TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE events (id TEXT PRIMARY KEY)")
            try db.execute(sql: "CREATE TABLE inbox_items (id TEXT PRIMARY KEY, posting_json TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE career_context (bad_column TEXT)")
        }
        try v1.migrate(database.queue)
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO applications (id, posting_json) VALUES ('app_preserve', '{\"future\":true}')")
        }
        try database.close()
        do {
            _ = try ProjectDatabase.openExisting(url: url, writable: true)
            throw Failure("Invalid v2 migration was accepted.")
        } catch ProjectDatabaseError.migrationFailed { }
        let readOnly = try ProjectDatabase.openExisting(url: url, writable: false)
        defer { try? readOnly.close() }
        let preservedPosting = try readOnly.queue.read { db in
            try String.fetchOne(db, sql: "SELECT posting_json FROM applications WHERE id = 'app_preserve'")
        }
        try require(preservedPosting?.contains("future") == true, "Failed migration modified existing Application data.")
    }

    private static func createLoaderCompatibleV1Schema(in database: ProjectDatabase) throws {
        var v1 = DatabaseMigrator()
        v1.registerMigration("v1") { db in
            try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY NOT NULL, schema_version TEXT NOT NULL, posting_origin TEXT NOT NULL, posting_json TEXT NOT NULL, rating TEXT, notes TEXT, status TEXT NOT NULL, stage TEXT, priority TEXT NOT NULL, applied_date TEXT, last_updated TEXT, next_follow_up TEXT, contact_text TEXT, source_text TEXT)")
            try db.execute(sql: "CREATE TABLE events (id TEXT PRIMARY KEY NOT NULL, application_id TEXT NOT NULL, date TEXT NOT NULL, type TEXT NOT NULL, detail TEXT, source TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE inbox_items (id TEXT PRIMARY KEY NOT NULL, schema_version TEXT NOT NULL, capture_source TEXT NOT NULL, captured_at TEXT NOT NULL, collection_status TEXT NOT NULL, application_id TEXT, posting_json TEXT NOT NULL)")
        }
        try v1.migrate(database.queue)
    }

    private static func profile() -> CandidateProfile {
        CandidateProfile(
            basics: .init(fullName: "测试候选人", location: "杭州", currentTitle: "解决方案工程师"),
            education: [], workExperience: [], projects: [],
            skills: [.init(id: "skill_swift", title: "Swift", organization: nil, description: "原始技能描述", startDate: nil, endDate: nil, source: source(), attributes: nil)],
            languages: [], careerSummary: nil
        )
    }

    private static func policy() -> MatchingPolicy {
        .init(targetLocations: ["杭州"], targetRoles: ["解决方案工程师"], salaryExpectation: nil, hardConstraints: [], preferences: [], ratingCriteria: [])
    }

    private static func request(
        revision: String,
        key: String,
        profile: [CareerContextPatchOperation] = [],
        policy: [CareerContextPatchOperation] = [],
        deletions: [CareerContextEntryDeletion] = [],
        authorization: CareerPolicyAuthorization = .none
    ) -> CareerContextPatchRequest {
        .init(expectedRevision: revision, idempotencyKey: key, actor: .ai, policyAuthorization: authorization, profileOperations: profile, policyOperations: policy, entryDeletions: deletions)
    }

    private static func initializationRequest(
        key: String,
        reason: String = "用户确认初始化职业信息",
        policy: MatchingPolicy? = nil,
        authorization: CareerPolicyAuthorization = .none
    ) -> CareerContextInitializationRequest {
        .init(
            expectedProjectID: "project_1234567890abcdef12345678",
            candidateProfile: profile(),
            matchingPolicy: policy ?? Self.policy(),
            idempotencyKey: key,
            actor: .ai,
            changeReason: reason,
            policyAuthorization: authorization
        )
    }

    private static func source() -> CareerSourceMetadata { .init(source: "fixture", observedAt: "2026-11-24T00:00:00Z", datePrecision: .day) }
    private static func fixedNow() -> Date { Date(timeIntervalSince1970: 1_795_996_800) }

    private static func injectUnknownProfileField(database: ProjectDatabase) throws {
        try database.queue.write { db in
            let original = try String.fetchOne(db, sql: "SELECT profile_json FROM career_context WHERE singleton_id = 1")!
            var object = try JSONSerialization.jsonObject(with: Data(original.utf8)) as! [String: Any]
            object["future_profile_field"] = ["keep": true]
            let updated = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
            try db.execute(sql: "UPDATE career_context SET profile_json = ? WHERE singleton_id = 1", arguments: [updated])
        }
    }

    private static func rawProfile(_ database: ProjectDatabase) -> String {
        try! database.queue.read { db in try String.fetchOne(db, sql: "SELECT profile_json FROM career_context WHERE singleton_id = 1")! }
    }
}

private struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw Failure(message) }
}
