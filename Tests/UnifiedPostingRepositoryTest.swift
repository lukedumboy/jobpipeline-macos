import Foundation
import GRDB

@main
struct UnifiedPostingRepositoryTest {
    static func main() throws {
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("UnifiedPostingRepository-\(UUID())", isDirectory: true)
        try FileManager.default.copyItem(at: fixture, to: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let database = try JSONLProjectImporter().import(projectRootURL: scratch, databaseURL: scratch.appendingPathComponent("data/unified-test.sqlite"), targetMigrationForTesting: "v3")
        defer { try? database.close() }
        let legacy = try SQLiteProjectLoader().load(projectRootURL: scratch, database: database)
        precondition(!legacy.applications.isEmpty)
        let isolatedMigrator = DatabaseMigrations.makeMigrator()
        try isolatedMigrator.migrate(database.queue, upTo: DatabaseMigrations.sharedPostings)
        try isolatedMigrator.migrate(database.queue, upTo: DatabaseMigrations.sharedPostings)
        let backupDirectory = scratch.appendingPathComponent("data/migration-backups", isDirectory: true)
        let backupFiles = try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("before-unified-postings-") && $0.pathExtension == "sqlite" }
        precondition(backupFiles.count == 1)
        let backupDatabase = try ProjectDatabase(url: backupFiles[0], createIfMissing: false, readOnly: true)
        let backupSnapshot = try SQLiteProjectLoader().load(projectRootURL: scratch, database: backupDatabase)
        precondition(backupSnapshot.applications == legacy.applications && backupSnapshot.events == legacy.events)
        try backupDatabase.close()
        let migrated = try SQLiteProjectLoader().load(projectRootURL: scratch, database: database)
        precondition(migrated.applications == legacy.applications && migrated.events == legacy.events)
        let direct = try JSONLProjectImporter().import(projectRootURL: scratch, databaseURL: scratch.appendingPathComponent("data/unified-direct.sqlite"))
        defer { try? direct.close() }
        let directSnapshot = try SQLiteProjectLoader().load(projectRootURL: scratch, database: direct)
        precondition(directSnapshot.applications == migrated.applications && directSnapshot.events == migrated.events)
        try verifyPostingReplacement(in: direct, applicationID: directSnapshot.applications[0].id)
        let repository = SQLiteProjectRepository(database: database)
        let application = migrated.applications[0]
        let created = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected, applicationID: application.id, posting: application.posting))
        precondition(created.created)
        let inbox = try repository.inboxItem(id: created.inboxID)
        do {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO job_postings (id, posting_json) SELECT 'fixture:other', posting_json FROM job_postings LIMIT 1")
                try db.execute(sql: "UPDATE inbox_items SET posting_id = 'fixture:other' WHERE id = ?", arguments: [inbox.id])
            }
            fatalError("Linked records must reject mismatched Posting IDs")
        } catch is DatabaseError { }
        let linkedAfterRejectedWrite = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [inbox.id])
        }
        precondition(linkedAfterRejectedWrite != "fixture:other")
        let beforeApplication = try repository.application(id: application.id)
        var staleDraft = ApplicationDraft(application: beforeApplication)
        staleDraft.notes = "未保存的测试草稿"
        let beforeRevision = ApplicationRevision.value(for: beforeApplication)
        _ = try repository.update(request: .init(applicationID: application.id, operations: [.init(path: "posting.job.salary_text", value: .string("fixture-updated-salary"))], postingMode: "replace_provided", expectedRevision: beforeRevision, event: nil))
        let afterApplication = try repository.application(id: application.id)
        let afterInbox = try repository.inboxItem(id: inbox.id)
        precondition(afterApplication.posting.job.salaryText == "fixture-updated-salary")
        precondition(afterInbox.posting.job.salaryText == "fixture-updated-salary")
        precondition(ApplicationRevision.value(for: afterApplication) != beforeRevision)
        precondition(InboxRevision.value(for: afterInbox) != InboxRevision.value(for: inbox))
        do {
            _ = try repository.save(draft: staleDraft)
            fatalError("Draft based on an outdated Posting must not overwrite newer data")
        } catch SQLiteProjectRepositoryError.staleApplication { }
        let unlinked = try repository.updateInboxManagement(inboxID: afterInbox.id, collectionStatus: .reviewed, applicationID: nil, expectedRevision: InboxRevision.value(for: afterInbox))
        let unlinkedIDs = try database.queue.read { db in
            (try String.fetchOne(db, sql: "SELECT posting_id FROM applications WHERE id = ?", arguments: [application.id]),
             try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [inbox.id]))
        }
        precondition(unlinked.applicationID == nil && unlinkedIDs.0 != unlinkedIDs.1)
        let relinked = try repository.updateInboxManagement(inboxID: unlinked.id, collectionStatus: .collected, applicationID: application.id, expectedRevision: InboxRevision.value(for: unlinked))
        let relinkedIDs = try database.queue.read { db in
            (try String.fetchOne(db, sql: "SELECT posting_id FROM applications WHERE id = ?", arguments: [application.id]),
             try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [inbox.id]))
        }
        precondition(relinked.applicationID == application.id && relinkedIDs.0 == relinkedIDs.1)
        precondition(relinked.posting.metadata.sourceURL != nil)
        var truncatedObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(relinked.posting)) as! [String: Any]
        var truncatedCompany = truncatedObject["company"] as! [String: Any]
        truncatedCompany["name"] = "示例..."
        truncatedObject["company"] = truncatedCompany
        let truncatedJSON = String(decoding: try JSONSerialization.data(withJSONObject: truncatedObject), as: UTF8.self)
        try database.queue.write { db in try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [truncatedJSON, relinkedIDs.0]) }
        var fullCompany = truncatedCompany
        fullCompany["name"] = "示例科技有限公司"
        truncatedObject["company"] = fullCompany
        let capture = try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: truncatedObject))
        let enrichment = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: capture))
        precondition(enrichment.didMutate && enrichment.enrichedFields.contains("company.name"))
        let enrichedApplication = try repository.application(id: application.id)
        let enrichedInbox = try repository.inboxItem(id: inbox.id)
        precondition(enrichedApplication.posting.company.name == "示例科技有限公司" && enrichedInbox.posting.company.name == "示例科技有限公司")
        let cases: [(old: String?, new: String?, markedTruncated: Bool, shouldChange: Bool)] = [
            (nil, "上海盈舟贸易有限公司", false, true),
            ("上海盈舟贸易有限公司", "盈舟", false, true),
            ("澳发软件", "无关企业北京分公司", false, true),
            ("上海盈舟贸易…", "盈舟科技", false, true),
            ("上海盈舟贸易有限公司", "  上海盈舟贸易有限公司 ", false, false),
            ("上海盈舟贸易有限公司", nil, false, false),
            ("上海盈舟贸易有限公司", "  ", false, false),
            ("上海盈舟贸易有限公司", "盈舟...", false, false),
            ("上海盈舟贸易有限公司", "盈舟…", false, false),
            ("上海盈舟贸易有限公司", "盈舟", true, false)
        ]
        for (oldName, newName, markedTruncated, shouldChange) in cases {
            var oldObject = truncatedObject
            var oldCompany = oldObject["company"] as! [String: Any]
            oldCompany["name"] = oldName ?? NSNull()
            oldObject["company"] = oldCompany
            let oldJSON = String(decoding: try JSONSerialization.data(withJSONObject: oldObject), as: UTF8.self)
            try database.queue.write { db in try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [oldJSON, relinkedIDs.0]) }
            var candidateObject = oldObject
            var candidateCompany = oldCompany
            candidateCompany["name"] = newName ?? NSNull()
            candidateObject["company"] = candidateCompany
            if markedTruncated {
                var metadata = candidateObject["metadata"] as! [String: Any]
                metadata["errors"] = ["desktop_company_name_truncated"]
                candidateObject["metadata"] = metadata
            }
            let priorApplication = try repository.application(id: application.id)
            let priorInbox = try repository.inboxItem(id: inbox.id)
            let candidate = try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: candidateObject))
            let outcome = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: candidate))
            precondition(outcome.didMutate == shouldChange, "Unexpected company enrichment outcome for \(oldName ?? "nil") → \(newName ?? "nil")")
            let updatedApplication = try repository.application(id: application.id)
            let updatedInbox = try repository.inboxItem(id: inbox.id)
            precondition(updatedApplication.posting.company.name == (shouldChange ? newName : oldName))
            precondition(updatedInbox.posting.company.name == updatedApplication.posting.company.name)
            precondition((ApplicationRevision.value(for: updatedApplication) != ApplicationRevision.value(for: priorApplication)) == shouldChange)
            precondition((InboxRevision.value(for: updatedInbox) != InboxRevision.value(for: priorInbox)) == shouldChange)
        }
        let currentInbox = try repository.inboxItem(id: inbox.id)
        try repository.deleteInbox(id: currentInbox.id, expectedRevision: InboxRevision.value(for: currentInbox))
        let afterDeletion = try repository.application(id: application.id)
        precondition(afterDeletion.posting.job.salaryText == "fixture-updated-salary")
        try database.checkIntegrity()

        let migrationScratch = FileManager.default.temporaryDirectory.appendingPathComponent("UnifiedPostingMigrationService-\(UUID())", isDirectory: true)
        try FileManager.default.copyItem(at: fixture, to: migrationScratch)
        defer { try? FileManager.default.removeItem(at: migrationScratch) }
        let sourceProject = try ProjectLoader().load(rootURL: migrationScratch)
        let sourceApplication = sourceProject.applications[0]
        var rawObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sourceApplication.posting)) as! [String: Any]
        var company = rawObject["company"] as! [String: Any]
        company["name"] = "合成冲突公司"
        rawObject["company"] = company
        let incomingPosting = try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: rawObject))
        let linked = JobInboxItem(schemaVersion: "1.0", id: "inbox_0001", captureSource: .safariDOM,
                                  capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected,
                                  applicationID: sourceApplication.id, posting: incomingPosting)
        var linkedJSON = try JSONEncoder().encode(linked)
        linkedJSON.append(0x0A)
        try linkedJSON.write(to: migrationScratch.appendingPathComponent("data/inbox.jsonl"))
        let result = try JSONLToSQLiteMigrationService().migrate(projectRootURL: migrationScratch)
        let serviceDatabase = try ProjectDatabase(url: result.databaseURL, createIfMissing: false)
        defer { try? serviceDatabase.close() }
        let serviceSnapshot = try SQLiteProjectLoader().load(projectRootURL: migrationScratch, database: serviceDatabase)
        precondition(serviceSnapshot.applications == legacy.applications && serviceSnapshot.events == legacy.events)
        let linkedResult = serviceSnapshot.inboxItems.first { $0.id == linked.id }
        precondition(linkedResult?.posting == serviceSnapshot.applications.first { $0.id == sourceApplication.id }?.posting)
        let conflictCount = try serviceDatabase.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM posting_migration_conflicts WHERE inbox_id = ?", arguments: [linked.id]) }
        precondition((conflictCount ?? 0) > 0)
        try database.migrate()
        // Exercise the real SQLite v5 conversion with the percentage fields
        // sent by MCP, including a durable replay and shared Posting reference.
        var conversionObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(application.posting)) as! [String: Any]
        var conversionMetadata = conversionObject["metadata"] as! [String: Any]
        conversionMetadata["source_url"] = "https://www.zhipin.com/job_detail/fixture-v5-conversion.html"
        conversionObject["metadata"] = conversionMetadata
        let conversionPosting = try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: conversionObject))
        let conversionCreated = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: conversionPosting))
        let conversionInbox = try repository.inboxItem(id: conversionCreated.inboxID)
        let conversionRequest = SQLiteInboxConversionRequest(
            inboxID: conversionInbox.id, expectedInboxRevision: InboxRevision.value(for: conversionInbox)!,
            assessment: ApplicationAssessment(notes: "fixture", matchScore: 85, scoreOrigin: "evaluated", eligibility: "needs_verification", ratingPolicyVersion: 1),
            tracking: ApplicationTracking(status: "applied", stage: nil, priority: "medium", appliedDate: "2026-11-21", lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture"),
            event: ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: "fixture", source: "user")
        )
        let conversionResult = try repository.convertInboxToApplication(conversionRequest)
        guard conversionResult.status == .created, let convertedID = conversionResult.applicationID else { fatalError("v5 conversion failed") }
        let converted = try repository.application(id: convertedID)
        let convertedInbox = try repository.inboxItem(id: conversionInbox.id)
        let convertedEvents = try repository.events(applicationID: convertedID)
        precondition(converted.assessment.matchScore == 85 && converted.assessment.scoreOrigin == "evaluated" && converted.assessment.eligibility == "needs_verification" && converted.assessment.ratingPolicyVersion == 1)
        precondition(convertedInbox.applicationID == convertedID && converted.posting == conversionPosting && convertedEvents.count == 1 && convertedEvents[0].type == "applied")
        let postingReferences = try database.queue.read { db in
            (try String.fetchOne(db, sql: "SELECT posting_id FROM applications WHERE id = ?", arguments: [convertedID]), try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [conversionInbox.id]))
        }
        precondition(postingReferences.0 != nil && postingReferences.0 == postingReferences.1)
        let replay = try repository.convertInboxToApplication(conversionRequest)
        precondition(replay.status == .alreadyConverted && replay.applicationID == convertedID && replay.eventID == conversionResult.eventID)
        let beforeScore = try repository.application(id: application.id)
        let oldNotes = beforeScore.assessment.notes
        let oldTracking = beforeScore.tracking
        let zero = try repository.updateMatchScore(applicationID: application.id, score: 0, origin: "evaluated", eligibility: "needs_verification", policyVersion: 1, expectedRevision: ApplicationRevision.value(for: beforeScore))
        precondition(zero.assessment.matchScore == 0 && zero.assessment.notes == oldNotes && zero.tracking == oldTracking)
        let nullScore = try repository.updateMatchScore(applicationID: application.id, score: nil, origin: nil, eligibility: nil, policyVersion: nil, expectedRevision: ApplicationRevision.value(for: zero))
        precondition(nullScore.assessment.matchScore == nil)
        do {
            _ = try repository.updateMatchScore(applicationID: application.id, score: 101, origin: "evaluated", eligibility: nil, policyVersion: nil, expectedRevision: ApplicationRevision.value(for: nullScore))
            fatalError("Invalid score accepted")
        } catch SQLiteProjectRepositoryError.invalidData { }
        let staleScoreDraft = ApplicationDraft(application: nullScore)
        let updatedScore = try repository.updateMatchScore(applicationID: application.id, score: 95, origin: "evaluated", eligibility: "eligible", policyVersion: 1, expectedRevision: ApplicationRevision.value(for: nullScore))
        do {
            _ = try repository.save(draft: staleScoreDraft)
            fatalError("Draft based on stale score accepted")
        } catch SQLiteProjectRepositoryError.staleApplication { }
        let scorePatch = try repository.update(request: .init(applicationID: application.id, operations: [.init(path: "assessment.match_score", value: .integer(80)), .init(path: "assessment.eligibility", value: .string("needs_verification"))], postingMode: "replace_provided", expectedRevision: ApplicationRevision.value(for: updatedScore), event: nil))
        precondition(scorePatch.updated && scorePatch.eventID == nil)
        let patchedScore = try repository.application(id: application.id)
        precondition(patchedScore.assessment.matchScore == 80 && patchedScore.assessment.eligibility == "needs_verification")
        let resetScore = try repository.updateMatchScore(applicationID: application.id, score: 95, origin: "evaluated", eligibility: "eligible", policyVersion: 1, expectedRevision: ApplicationRevision.value(for: patchedScore))
        let noteUpdate = try repository.updateAssessment(applicationID: application.id, assessment: ApplicationAssessment(notes: "fixture notes"), expectedRevision: ApplicationRevision.value(for: resetScore))
        precondition(noteUpdate.assessment.matchScore == 95)
        let beforeEditor = try repository.updateMatchScore(applicationID: application.id, score: 82, origin: "evaluated", eligibility: "needs_verification", policyVersion: nil, expectedRevision: ApplicationRevision.value(for: noteUpdate))
        let editorEvents = try repository.events(applicationID: application.id)
        var scoreDraft = ApplicationDraft(application: beforeEditor)
        scoreDraft.matchScore = "85"
        let editorSaved = try repository.save(draft: scoreDraft)
        precondition(editorSaved.assessment.matchScore == 85 && editorSaved.assessment.notes == beforeEditor.assessment.notes && editorSaved.posting == beforeEditor.posting && editorSaved.tracking == beforeEditor.tracking)
        let afterEditorEvents = try repository.events(applicationID: application.id)
        precondition(afterEditorEvents == editorEvents)
        let reread = try repository.application(id: application.id)
        precondition(reread.assessment.matchScore == 85)
        var clearDraft = ApplicationDraft(application: reread)
        clearDraft.matchScore = ""
        let cleared = try repository.save(draft: clearDraft)
        precondition(cleared.assessment.matchScore == nil && cleared.assessment.scoreOrigin == nil)
        let restored = try repository.updateMatchScore(applicationID: application.id, score: 95, origin: "evaluated", eligibility: "eligible", policyVersion: 1, expectedRevision: ApplicationRevision.value(for: cleared))
        precondition(restored.assessment.matchScore == 95)
        try database.migrate()
        let reopenedDatabase = try ProjectDatabase(url: database.url, createIfMissing: false, readOnly: true)
        let reopenedApplication = try SQLiteProjectRepository(database: reopenedDatabase).application(id: application.id)
        precondition(reopenedApplication.assessment.matchScore == 95 && reopenedApplication.assessment.notes == "fixture notes")
        try reopenedDatabase.close()
        print("Unified Posting repository integration tests passed")
    }

    private static func verifyPostingReplacement(in database: ProjectDatabase, applicationID: String) throws {
        try database.migrate()
        let repository = SQLiteProjectRepository(database: database)
        let original = try repository.application(id: applicationID)
        var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original.posting)) as! [String: Any]
        var metadata = payload["metadata"] as! [String: Any]
        metadata["source_url"] = NSNull()
        payload["metadata"] = metadata
        let legacyJSON = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let oldPostingID = try database.queue.write { db -> String in
            let id = try String.fetchOne(db, sql: "SELECT posting_id FROM applications WHERE id = ?", arguments: [applicationID])!
            try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [legacyJSON, id])
            try db.execute(sql: "UPDATE applications SET posting_origin = 'legacy_import', status = 'rejected' WHERE id = ?", arguments: [applicationID])
            return id
        }
        let legacy = try repository.application(id: applicationID)
        let application = try repository.updateMatchScore(applicationID: applicationID, score: 82, origin: "evaluated", eligibility: "eligible", policyVersion: 1, expectedRevision: ApplicationRevision.value(for: legacy))
        let events = try repository.events(applicationID: applicationID)
        precondition(!events.isEmpty)
        var job = payload["job"] as! [String: Any]
        let title = job["title"]
        job["title"] = "无关岗位"
        payload["job"] = job
        metadata["source_url"] = "https://www.zhipin.com/job_detail/replacement-conflict.html"
        payload["metadata"] = metadata
        let conflictBytes = try JSONSerialization.data(withJSONObject: payload)
        let conflictPosting = try JSONDecoder().decode(ApplicationPosting.self, from: conflictBytes)
        let conflict = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: conflictPosting))
        let conflictInbox = try repository.inboxItem(id: conflict.inboxID)
        let revision = ApplicationRevision.value(for: application)
        func request(for inbox: JobInboxItem, applicationRevision: String? = nil, inboxRevision: String? = nil) -> ApplicationPostingReplacementRequest {
            .init(expectedProjectID: "test-project", applicationID: applicationID, inboxID: inbox.id,
                  expectedApplicationRevision: applicationRevision ?? revision, expectedInboxRevision: inboxRevision ?? InboxRevision.value(for: inbox)!)
        }
        do {
            _ = try repository.replaceApplicationPosting(request(for: conflictInbox))
            fatalError("A different role was accepted")
        } catch SQLiteProjectRepositoryError.postingReplacementConflict { }

        job["title"] = title
        job["description"] = "完整 JD"
        payload["job"] = job
        metadata["source_url"] = "https://www.zhipin.com/job_detail/replacement-target.html"
        payload["metadata"] = metadata
        payload["fixture_unknown_field"] = "preserve raw capture"
        let capturedBytes = try JSONSerialization.data(withJSONObject: payload)
        let capturedJSON = String(decoding: capturedBytes, as: UTF8.self)
        let capturedPosting = try JSONDecoder().decode(ApplicationPosting.self, from: capturedBytes)
        let capture = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .reviewed, posting: capturedPosting, rawPostingJSON: capturedJSON))
        let target = try repository.inboxItem(id: capture.inboxID)
        let replacement = request(for: target)
        do {
            _ = try repository.replaceApplicationPosting(request(for: target, applicationRevision: "stale"))
            fatalError("A stale Application revision was accepted")
        } catch SQLiteProjectRepositoryError.staleApplication { }
        do {
            _ = try repository.replaceApplicationPosting(request(for: target, inboxRevision: "stale"))
            fatalError("A stale Inbox revision was accepted")
        } catch SQLiteProjectRepositoryError.staleInbox { }

        // Fail after both links change, when the transaction attempts cleanup.
        try database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fixture_fail_cleanup BEFORE DELETE ON job_postings
                BEGIN SELECT RAISE(ABORT, 'fixture cleanup failure'); END
                """)
        }
        do {
            _ = try repository.replaceApplicationPosting(replacement)
            fatalError("Expected cleanup to fail")
        } catch let error as DatabaseError {
            precondition(error.message == "fixture cleanup failure")
        }
        let rolledBackApplication = try repository.application(id: applicationID)
        let rolledBackInbox = try repository.inboxItem(id: target.id)
        precondition(rolledBackApplication == application && rolledBackInbox == target)
        try database.queue.write { db in try db.execute(sql: "DROP TRIGGER fixture_fail_cleanup") }

        let result = try repository.replaceApplicationPosting(replacement)
        let updated = try repository.application(id: applicationID)
        let linked = try repository.inboxItem(id: target.id)
        let updatedEvents = try repository.events(applicationID: applicationID)
        precondition(!result.idempotentReplay && result.applicationID == applicationID && result.inboxID == target.id)
        precondition(result.applicationRevision != revision && result.applicationRevision == ApplicationRevision.value(for: updated))
        precondition(result.inboxRevision != InboxRevision.value(for: target) && result.inboxRevision == InboxRevision.value(for: linked))
        precondition(updated.posting == target.posting && updated.postingOrigin == application.postingOrigin)
        precondition(updated.assessment == application.assessment && updated.tracking == application.tracking && updatedEvents == events)
        precondition(linked.applicationID == applicationID && linked.collectionStatus == target.collectionStatus)
        try database.queue.read { db in
            let postingID = try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [target.id])
            let previousPosting = try String.fetchOne(db, sql: "SELECT id FROM job_postings WHERE id = ?", arguments: [oldPostingID])
            let rawPosting = try String.fetchOne(db, sql: "SELECT posting_json FROM job_postings WHERE id = ?", arguments: [result.postingID])
            precondition(postingID == result.postingID && previousPosting == nil && rawPosting == capturedJSON)
        }

        let replay = try repository.replaceApplicationPosting(replacement)
        precondition(replay.idempotentReplay && replay.postingID == result.postingID)
        precondition(replay.applicationRevision == result.applicationRevision && replay.inboxRevision == result.inboxRevision)
        do {
            _ = try repository.replaceApplicationPosting(request(for: conflictInbox, applicationRevision: result.applicationRevision))
            fatalError("Replacing the Posting of an Application linked to another Inbox was allowed")
        } catch let SQLiteProjectRepositoryError.postingReplacementConflict(message) {
            precondition(message == "Application 已关联到另一个 Inbox。")
        }
        let otherApplicationID = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM applications WHERE id != ? ORDER BY id LIMIT 1", arguments: [applicationID])!
        }
        let ownedInbox = try repository.updateInboxManagement(inboxID: conflictInbox.id, collectionStatus: .collected,
                                                               applicationID: otherApplicationID, expectedRevision: InboxRevision.value(for: conflictInbox))
        do {
            _ = try repository.replaceApplicationPosting(request(for: ownedInbox, applicationRevision: result.applicationRevision))
            fatalError("An Inbox linked to another Application was accepted")
        } catch let SQLiteProjectRepositoryError.postingReplacementConflict(message) {
            precondition(message == "目标 Inbox 已关联到其他 Application。")
        }
        try database.checkIntegrity()
    }

}
