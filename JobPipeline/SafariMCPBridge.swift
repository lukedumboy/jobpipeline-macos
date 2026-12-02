import Combine
import AppKit
import Foundation
import SafariServices

@MainActor
final class SafariMCPBridge: ObservableObject {
    private let endpoint = URL(string: "http://127.0.0.1:3333/internal/next")!
    private let extensionIdentifier = "com.example.JobPipeline.JobPipelineSafariExtension"
    private var task: Task<Void, Never>?
    private weak var projectStore: ProjectStore?
    private var bridgeToken: String?
    private let mirroringWindowService = MirroringWindowService()
    private let mirroringCaptureService = MirroringCaptureService()
    private let mirroringPageCaptureService = MirroringPageCaptureService.shared
    private let maximumMirroringFrameBytes = 3 * 1024 * 1024

    func start(projectStore: ProjectStore, bridgeToken: String) {
        guard task == nil else { return }
        self.projectStore = projectStore
        self.bridgeToken = bridgeToken
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.fetchAndDispatch()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func fetchAndDispatch() async {
        do {
            var nextRequest = URLRequest(url: endpoint)
            nextRequest.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
            let (data, response) = try await URLSession.shared.data(for: nextRequest)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }

            if let request = try? JSONDecoder().decode(CareerDocumentBridgeRequest.self, from: data) {
                await handleCareerDocumentRequest(request)
                return
            }

            guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let requestID = request["requestId"] as? String else { return }

            if request["type"] as? String == "locate_safari_job_tab" {
                await handleSafariTabLocation(requestID: requestID, request: request)
                return
            }

            if request["type"] as? String == "safari_probe" {
                SFSafariApplication.dispatchMessage(withName: "jobPipelineProbe", toExtensionWithIdentifier: extensionIdentifier, userInfo: ["requestId": requestID]) { error in
                    Task { @MainActor in
                        if let error {
                            NSLog("JobPipeline Safari probe dispatch failed: %@", error.localizedDescription)
                            await self.reportState(requestID, state: "native_dispatch_failed", detail: error.localizedDescription)
                        } else {
                            NSLog("JobPipeline Safari probe dispatch completed without error: %@", requestID)
                            await self.reportState(requestID, state: "native_dispatched", detail: "probe dispatch completion returned without error; worker pong pending")
                        }
                    }
                }
                return
            }

            if request["type"] as? String == "create_application" {
                await handleApplicationCreation(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "update_application" {
                await handleApplicationUpdate(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "replace_application_posting" {
                await handlePostingReplacement(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "delete_application_event" {
                await handleEventDeletion(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "initialize_career_context" {
                await handleCareerContextInitialization(requestID: requestID, payload: request["payload"])
                return
            }
            if let type = request["type"] as? String, ["update_candidate_profile", "update_matching_policy", "update_communication_policy"].contains(type) {
                await handleCareerContextPatch(requestID: requestID, type: type, payload: request["payload"])
                return
            }
            if request["type"] as? String == "convert_inbox_to_application" {
                await handleInboxConversion(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "delete_inbox_items" {
                await handleInboxDeletion(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "update_inbox_item_status" {
                await handleInboxStatusUpdate(requestID: requestID, payload: request["payload"])
                return
            }
            if request["type"] as? String == "capture_current_iphone_frame" {
                await captureCurrentMirroringFrame(requestID: requestID)
                return
            }
            if request["type"] as? String == "capture_current_iphone_page" {
                await captureCurrentMirroringPage(requestID: requestID)
                return
            }

            if let readType = request["type"] as? String,
               ["search_applications", "get_application", "list_inbox_items", "get_inbox_item", "get_career_context", "get_project_metadata"].contains(readType) {
                await handleApplicationRead(requestID: requestID, type: readType, payload: request["payload"])
                return
            }

            guard let url = request["url"] as? String,
                  isAllowedBossURL(url) else { return }
            let debug = request["debug"] as? Bool ?? false
            SFSafariApplication.dispatchMessage(withName: "extractBossJob", toExtensionWithIdentifier: extensionIdentifier, userInfo: ["requestId": requestID, "url": url, "debug": debug]) { error in
                Task { @MainActor in
                    if let error {
                        NSLog("JobPipeline Safari MCP dispatch failed: %@", error.localizedDescription)
                        await self.reportState(requestID, state: "native_dispatch_failed", detail: error.localizedDescription)
                    } else {
                        await self.reportState(requestID, state: "native_dispatched", detail: "dispatch completion returned without error; extension receipt pending")
                    }
                }
            }
        } catch { /* The optional local MCP bridge is not running. */ }
    }

    private func handleApplicationCreation(requestID: String, payload: Any?) async {
        guard let projectStore else {
            await reportApplicationResult(requestID, error: BridgeCreationError(code: "project_unavailable", message: "JobPipeline 当前没有打开可写项目。"))
            return
        }
        guard let payload,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let creation = try? JSONDecoder().decode(ApplicationCreationRequest.self, from: data) else {
            await reportApplicationResult(requestID, error: BridgeCreationError(code: "invalid_request", message: "创建请求不符合 Application Schema v2。"))
            return
        }

        do {
            try projectStore.requireScoreStorageForMCP()
            let outcome = try projectStore.createApplication(request: creation)
            await reportApplicationResult(requestID, outcome: outcome)
        } catch let error as ProjectWriteError {
            await reportApplicationResult(requestID, error: BridgeCreationError(code: creationErrorCode(error), message: error.localizedDescription))
        } catch {
            await reportApplicationResult(requestID, error: BridgeCreationError(code: "write_failed", message: error.localizedDescription))
        }
    }

    private func handleApplicationUpdate(requestID: String, payload: Any?) async {
        guard let projectStore else { await reportApplicationUpdateResult(requestID, error: BridgeCreationError(code: "no_open_project", message: "JobPipeline 当前没有打开项目。")); return }
        guard let payload, JSONSerialization.isValidJSONObject(payload), let data = try? JSONSerialization.data(withJSONObject: payload), let update = try? JSONDecoder().decode(ApplicationUpdateRequest.self, from: data) else {
            await reportApplicationUpdateResult(requestID, error: BridgeCreationError(code: "validation_error", message: "更新请求格式无效。")); return
        }
        do {
            let outcome = try projectStore.updateApplication(request: update)
            await reportApplicationUpdateResult(requestID, outcome: outcome)
        } catch let error as ProjectWriteError {
            let code: String
            switch error { case .applicationNotFound: code = "not_found"; case .staleApplication: code = "conflict"; case .unsavedApplicationChanges: code = "unsaved_changes"; case .permissionDenied: code = "unauthorized"; case let .invalidData(message): code = message.hasPrefix("migration_required:") ? "migration_required" : "validation_error"; default: code = "update_failed" }
            await reportApplicationUpdateResult(requestID, error: BridgeCreationError(code: code, message: error.localizedDescription))
        } catch { await reportApplicationUpdateResult(requestID, error: BridgeCreationError(code: "update_failed", message: error.localizedDescription)) }
    }

    private func handleCareerContextInitialization(requestID: String, payload: Any?) async {
        guard let projectStore else {
            await reportCareerContextInitializationResult(requestID, error: BridgeCreationError(code: "no_project_open", message: "JobPipeline 当前没有打开项目。"))
            return
        }
        guard let payload,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let request = try? JSONDecoder().decode(CareerContextInitializationRequest.self, from: data) else {
            await reportCareerContextInitializationResult(requestID, error: BridgeCreationError(code: "validation_error", message: "Career Context 初始化请求格式无效。"))
            return
        }

        do {
            let outcome = try projectStore.initializeCareerContext(request: request)
            await reportCareerContextInitializationResult(requestID, outcome: outcome)
        } catch let error as SQLiteCareerContextRepositoryError {
            let code: String
            switch error {
            case .alreadyInitialized: code = "already_initialized"
            case .idempotencyConflict: code = "idempotency_conflict"
            case .policyAuthorizationRequired: code = "authorization_required"
            case .notInitialized, .staleRevision, .invalidData: code = "validation_error"
            }
            await reportCareerContextInitializationResult(requestID, error: BridgeCreationError(code: code, message: error.localizedDescription))
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .unsupportedStorageFormat: code = "unsupported_storage"
            case .permissionDenied: code = "read_only"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .applicationNotFound: code = "no_project_open"
            case .invalidData: code = "project_mismatch"
            default: code = "initialization_failed"
            }
            await reportCareerContextInitializationResult(requestID, error: BridgeCreationError(code: code, message: error.localizedDescription))
        } catch {
            await reportCareerContextInitializationResult(requestID, error: BridgeCreationError(code: "initialization_failed", message: error.localizedDescription))
        }
    }

    private func handleCareerContextPatch(requestID: String, type: String, payload: Any?) async {
        guard let projectStore else { await reportCareerContextPatchResult(requestID, error: .init(code: "no_project_open", message: "JobPipeline 当前没有打开项目。")); return }
        guard var object = payload as? [String: Any], let projectID = object["expected_project_id"] as? String,
              let reason = object["change_reason"] as? String, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await reportCareerContextPatchResult(requestID, error: .init(code: "validation_error", message: "更新请求缺少项目标识或变更原因。")); return
        }
        var communicationPolicy: CommunicationPolicy?
        if type == "update_communication_policy" {
            guard let policy = object["communication_policy"] as? [String: Any],
                  JSONSerialization.isValidJSONObject(policy),
                  let policyData = try? JSONSerialization.data(withJSONObject: policy),
                  let decodedPolicy = try? JSONDecoder().decode(CommunicationPolicy.self, from: policyData),
                  object["profile_operations"] == nil, object["policy_operations"] == nil, object["entry_deletions"] == nil else {
                await reportCareerContextPatchResult(requestID, error: .init(code: "validation_error", message: "沟通策略更新必须提供完整策略对象。"))
                return
            }
            communicationPolicy = decodedPolicy
            object["profile_operations"] = []; object["policy_operations"] = []; object["entry_deletions"] = []
        } else if type == "update_candidate_profile" {
            guard object["policy_operations"] == nil else { await reportCareerContextPatchResult(requestID, error: .init(code: "validation_error", message: "画像更新不能修改策略。")); return }
            object["policy_operations"] = []; object["policy_authorization"] = "none"
            if object["entry_deletions"] == nil { object["entry_deletions"] = [] }
        } else {
            guard object["profile_operations"] == nil, object["entry_deletions"] == nil else { await reportCareerContextPatchResult(requestID, error: .init(code: "validation_error", message: "策略更新不能修改画像。")); return }
            object["profile_operations"] = []; object["entry_deletions"] = []
        }
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object),
              let patch = try? JSONDecoder().decode(CareerContextPatchRequest.self, from: data) else {
            await reportCareerContextPatchResult(requestID, error: .init(code: "validation_error", message: "Career Context 更新请求格式无效。")); return
        }
        do {
            let outcome = try projectStore.patchCareerContext(expectedProjectID: projectID, request: patch, communicationPolicy: communicationPolicy)
            await reportCareerContextPatchResult(requestID, outcome: outcome, includesCommunicationPolicy: communicationPolicy != nil)
        } catch let error as SQLiteCareerContextRepositoryError {
            let code: String
            switch error {
            case .notInitialized: code = "not_initialized"
            case .staleRevision: code = "revision_conflict"
            case .idempotencyConflict: code = "idempotency_conflict"
            case .policyAuthorizationRequired: code = "authorization_required"
            case .alreadyInitialized, .invalidData: code = "validation_error"
            }
            let message = communicationPolicy != nil && error == .policyAuthorizationRequired
                ? "更新长期沟通偏好需要用户明确授权。"
                : error.localizedDescription
            await reportCareerContextPatchResult(requestID, error: .init(code: code, message: message))
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .unsupportedStorageFormat: code = "unsupported_storage"
            case .permissionDenied: code = "read_only"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .applicationNotFound: code = "no_project_open"
            case .invalidData: code = "project_mismatch"
            default: code = "update_failed"
            }
            await reportCareerContextPatchResult(requestID, error: .init(code: code, message: error.localizedDescription))
        } catch is DecodingError {
            await reportCareerContextPatchResult(requestID, error: .init(code: "validation_error", message: "Career Context 字段值不符合现有数据模型。"))
        } catch { await reportCareerContextPatchResult(requestID, error: .init(code: "update_failed", message: error.localizedDescription)) }
    }

    private func reportCareerContextPatchResult(
        _ requestID: String,
        outcome: CareerContextPatchOutcome? = nil,
        error: BridgeCreationError? = nil,
        includesCommunicationPolicy: Bool = false
    ) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/career-context-patch-result"), let bridgeToken else { return }
        var request = URLRequest(url: url); request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": outcome != nil]
        let encoder = JSONEncoder()
        if includesCommunicationPolicy { encoder.userInfo[CareerContextSnapshot.persistCommunicationPolicy] = true }
        if let outcome, let data = try? encoder.encode(outcome), let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { body["result"] = result }
        if let error { body["error"] = ["code": error.code, "message": error.message] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body); _ = try? await URLSession.shared.data(for: request)
    }

    private func handleInboxConversion(requestID: String, payload: Any?) async {
        guard let projectStore else {
            await reportInboxConversionResult(requestID, error: BridgeCreationError(code: "no_open_project", message: "JobPipeline 当前没有打开项目。"))
            return
        }
        guard let payload,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let request = try? JSONDecoder().decode(InboxApplicationConversionRequest.self, from: data) else {
            await reportInboxConversionResult(requestID, error: BridgeCreationError(code: "validation_error", message: "Inbox 转换请求格式无效。"))
            return
        }
        do {
            let outcome = try projectStore.convertInboxToApplication(request: request)
            await reportInboxConversionResult(requestID, outcome: outcome)
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .unsupportedStorageFormat: code = "unsupported_storage_format"
            case .staleApplication: code = "conflict"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .permissionDenied: code = "unauthorized"
            case .applicationNotFound: code = "no_open_project"
            case .invalidData: code = "validation_error"
            default: code = "conversion_failed"
            }
            await reportInboxConversionResult(requestID, error: BridgeCreationError(code: code, message: error.localizedDescription))
        } catch {
            await reportInboxConversionResult(requestID, error: BridgeCreationError(code: "conversion_failed", message: error.localizedDescription))
        }
    }

    private func handlePostingReplacement(requestID: String, payload: Any?) async {
        var body: [String: Any] = ["requestId": requestID, "ok": false]
        do {
            guard let projectStore else { throw ProjectWriteError.applicationNotFound }
            guard let payload, JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let input = try? JSONDecoder().decode(ApplicationPostingReplacementRequest.self, from: data) else {
                throw SQLiteProjectRepositoryError.invalidData("Posting 替换请求格式无效")
            }
            let outcome = try projectStore.replaceApplicationPosting(request: input)
            body["result"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(outcome))
            body["ok"] = true
        } catch let error as SQLiteProjectRepositoryError {
            let code: String
            switch error {
            case .inboxNotFound: code = "inbox_not_found"
            case .staleInbox: code = "inbox_revision_conflict"
            case .postingReplacementConflict: code = "posting_replacement_conflict"
            case .applicationNotFound: code = "application_not_found"
            case .staleApplication: code = "application_revision_conflict"
            case .invalidData: code = "validation_error"
            default: code = "posting_replacement_failed"
            }
            body["error"] = ["code": code, "message": error.localizedDescription]
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .applicationNotFound: code = "no_open_project"
            case .permissionDenied: code = "unauthorized"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .unsupportedStorageFormat: code = "unsupported_storage_format"
            case .invalidData: code = "project_mismatch"
            default: code = "posting_replacement_failed"
            }
            body["error"] = ["code": code, "message": error.localizedDescription]
        } catch { body["error"] = ["code": "posting_replacement_failed", "message": error.localizedDescription] }
        guard let url = URL(string: "http://127.0.0.1:3333/internal/posting-replacement-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func handleEventDeletion(requestID: String, payload: Any?) async {
        var body: [String: Any] = ["requestId": requestID, "ok": false]
        do {
            guard let projectStore else { throw ProjectWriteError.applicationNotFound }
            guard let payload, JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let input = try? JSONDecoder().decode(EventDeletionRequest.self, from: data) else {
                throw ProjectWriteError.invalidData("事件删除请求格式无效")
            }
            let outcome = try projectStore.deleteApplicationEvent(request: input)
            body["result"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(outcome))
            body["ok"] = true
        } catch let error as SQLiteProjectRepositoryError {
            let code: String
            switch error {
            case .eventNotFound: code = "event_not_found"
            case .applicationNotFound: code = "application_not_found"
            case .staleApplication: code = "application_revision_conflict"
            case let .invalidData(message): code = ["event_application_mismatch", "event_revision_conflict", "idempotency_conflict"].contains(message) ? message : "validation_error"
            default: code = "event_deletion_failed"
            }
            body["error"] = ["code": code, "message": error.localizedDescription]
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .applicationNotFound: code = "no_open_project"
            case .permissionDenied: code = "unauthorized"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .unsupportedStorageFormat: code = "unsupported_storage_format"
            case .invalidData: code = "project_mismatch"
            default: code = "event_deletion_failed"
            }
            body["error"] = ["code": code, "message": error.localizedDescription]
        } catch { body["error"] = ["code": "event_deletion_failed", "message": error.localizedDescription] }
        guard let url = URL(string: "http://127.0.0.1:3333/internal/event-deletion-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func handleInboxStatusUpdate(requestID: String, payload: Any?) async {
        var body: [String: Any] = ["requestId": requestID, "ok": false]
        do {
            guard let projectStore else { throw ProjectWriteError.applicationNotFound }
            guard let payload, JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let input = try? JSONDecoder().decode(InboxStatusUpdateRequest.self, from: data) else {
                throw ProjectWriteError.invalidData("Inbox 状态更新请求格式无效")
            }
            let outcome = try projectStore.updateInboxStatuses(request: input)
            let resultData = try JSONEncoder().encode(outcome)
            body["result"] = try JSONSerialization.jsonObject(with: resultData)
            body["ok"] = true
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .unsupportedStorageFormat: code = "unsupported_storage_format"
            case .staleApplication: code = "conflict"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .permissionDenied: code = "unauthorized"
            case .applicationNotFound: code = "no_open_project"
            case .invalidData: code = "validation_error"
            default: code = "inbox_status_update_failed"
            }
            body["error"] = ["code": code, "message": error.localizedDescription]
        } catch {
            body["error"] = ["code": "inbox_status_update_failed", "message": error.localizedDescription]
        }
        guard let url = URL(string: "http://127.0.0.1:3333/internal/inbox-status-update-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func handleInboxDeletion(requestID: String, payload: Any?) async {
        guard let projectStore else {
            await reportInboxDeletionResult(requestID, error: BridgeCreationError(code: "no_open_project", message: "JobPipeline 当前没有打开项目。"))
            return
        }
        guard let payload,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let request = try? JSONDecoder().decode(InboxBulkDeletionRequest.self, from: data) else {
            await reportInboxDeletionResult(requestID, error: BridgeCreationError(code: "validation_error", message: "Inbox 批量删除请求格式无效。"))
            return
        }
        do {
            let outcome = try projectStore.deleteInboxItems(request: request)
            await reportInboxDeletionResult(requestID, outcome: outcome)
        } catch let error as ProjectWriteError {
            let code: String
            switch error {
            case .unsupportedStorageFormat: code = "unsupported_storage_format"
            case .staleApplication: code = "conflict"
            case .unsavedApplicationChanges: code = "unsaved_changes"
            case .permissionDenied: code = "unauthorized"
            case .applicationNotFound: code = "no_open_project"
            case .invalidData: code = "validation_error"
            default: code = "inbox_deletion_failed"
            }
            await reportInboxDeletionResult(requestID, error: BridgeCreationError(code: code, message: error.localizedDescription))
        } catch {
            await reportInboxDeletionResult(requestID, error: BridgeCreationError(code: "inbox_deletion_failed", message: error.localizedDescription))
        }
    }

    private func handleCareerDocumentRequest(_ request: CareerDocumentBridgeRequest) async {
        let requestID = request.requestId
        let failure: BridgeReadError
        do {
            guard let projectStore else { throw CareerDocumentMCPError.noOpenProject }
            guard let input = request.payload else { throw CareerDocumentMCPError.validationError }
            guard let deadlineMs = request.deadlineMs, Date().timeIntervalSince1970 * 1000 < deadlineMs else {
                await reportApplicationReadFailure(requestID, error: .init(code: "timeout", message: "Career document request expired before execution. Read back before retrying a write."))
                return
            }
            let result = try projectStore.performCareerDocumentMCPRequest(request.type, request: input)
            try await reportCareerDocumentResult(requestID, result: result)
            return
        } catch let error as CareerDocumentMCPError {
            let message: String
            switch error {
            case .noOpenProject: message = "No JobPipeline project is open."
            case .projectMismatch: message = "expected_project_id does not identify the open project."
            case .validationError: message = "Invalid career document request."
            case .idempotencyConflict: message = "This idempotency key already belongs to a different create request."
            }
            failure = .init(code: error.rawValue, message: message)
        } catch let error as CareerDocumentError {
            let code: String
            switch error {
            case .notFound: code = "document_not_found"
            case .revisionConflict: code = "revision_conflict"
            case .workspaceChanged: code = "workspace_unavailable"
            default: code = "validation_error"
            }
            failure = .init(code: code, message: error.localizedDescription)
        } catch ProjectError.workspaceUnavailable {
            failure = .init(code: "workspace_unavailable", message: "The current workspace is unavailable.")
        } catch ProjectWriteError.permissionDenied {
            failure = .init(code: "permission_denied", message: "The current workspace is read-only.")
        } catch {
            // SQLite diagnostics may contain bound values. Do not expose document text.
            failure = .init(code: "career_document_operation_failed", message: "JobPipeline could not complete the career document operation.")
        }
        await reportApplicationReadFailure(requestID, error: failure)
    }

    private func handleApplicationRead(requestID: String, type: String, payload: Any?) async {
        guard let projectStore else {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: "no_open_project", message: "JobPipeline 当前没有打开可读取的项目。"))
            return
        }
        guard let payload,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload) else {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: "invalid_request", message: "读取请求格式无效。"))
            return
        }

        do {
            switch type {
            case "get_project_metadata":
                try await reportApplicationReadResult(requestID, result: projectStore.mcpProjectMetadata())
            case "search_applications":
                let request = try JSONDecoder().decode(ApplicationSearchRequest.self, from: data)
                try await reportApplicationReadResult(requestID, result: projectStore.searchApplications(request: request))
            case "get_application":
                let request = try JSONDecoder().decode(ApplicationIDRequest.self, from: data)
                try await reportApplicationReadResult(requestID, result: projectStore.application(id: request.applicationID))
            case "list_inbox_items":
                let request = try JSONDecoder().decode(InboxListRequest.self, from: data)
                try await reportApplicationReadResult(requestID, result: projectStore.listInboxItems(request: request))
            case "get_inbox_item":
                let request = try JSONDecoder().decode(InboxIDRequest.self, from: data)
                try await reportApplicationReadResult(requestID, result: projectStore.inboxItem(id: request.inboxID))
            case "get_career_context":
                try await reportApplicationReadResult(requestID, result: projectStore.careerContext())
            default:
                await reportApplicationReadFailure(requestID, error: BridgeReadError(code: "invalid_request", message: "未知的读取请求类型。"))
            }
        } catch let error as ApplicationReadError {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: readErrorCode(error), message: error.localizedDescription))
        } catch let error as InboxReadError {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: inboxReadErrorCode(error), message: error.localizedDescription))
        } catch let error as CareerContextReadError {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: careerContextReadErrorCode(error), message: error.localizedDescription))
        } catch {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: "invalid_request", message: error.localizedDescription))
        }
    }

    private func captureCurrentMirroringFrame(requestID: String) async {
        let inspected = await mirroringWindowService.inspect()
        guard case let .windowAvailable(window) = inspected else {
            await reportMirroringFrameFailure(
                requestID,
                error: mirroringCaptureError(for: inspected)
            )
            return
        }

        do {
            let captured = try await mirroringCaptureService.capture(
                window: window,
                using: mirroringWindowService,
                timeoutMilliseconds: 8_000
            )
            guard let png = NSBitmapImageRep(cgImage: captured.cgImage)
                .representation(using: .png, properties: [:]) else {
                await reportMirroringFrameFailure(
                    requestID,
                    error: BridgeCaptureError(code: "png_encoding_failed", message: "无法将镜像截图编码为 PNG。")
                )
                return
            }
            guard png.count <= maximumMirroringFrameBytes else {
                await reportMirroringFrameFailure(
                    requestID,
                    error: BridgeCaptureError(code: "image_too_large", message: "截图超过 MCP 传输大小限制。")
                )
                return
            }
            let formatter = ISO8601DateFormatter()
            await reportMirroringFrameResult(
                requestID,
                imageBase64: png.base64EncodedString(),
                metadata: [
                    "source_type": "iphone_mirroring_live_capture",
                    "capture_type": "single_frame",
                    "width": captured.cgImage.width,
                    "height": captured.cgImage.height,
                    "captured_at": formatter.string(from: .now),
                    "byte_size": png.count,
                ]
            )
        } catch {
            await reportMirroringFrameFailure(
                requestID,
                error: BridgeCaptureError(code: "capture_failed", message: error.localizedDescription)
            )
        }
    }

    private func captureCurrentMirroringPage(requestID: String) async {
        iphonePageBridgeLog(requestID, "MCP page capture request started")
        do {
            let pageCapture = try await mirroringPageCaptureService.captureCurrentPage(
                entryPoint: "mcp",
                requestID: requestID,
                // Node waits slightly longer than this cooperative limit, so
                // a timed-out MCP caller cannot leave a stale scroll workflow.
                maximumDuration: .seconds(110)
            )
            guard let stitched = pageCapture.stitchedImage else {
                await reportMirroringPageFailure(
                    requestID,
                    error: BridgeCaptureError(
                        code: "stitching_failed",
                        message: pageCapture.stitchingError ?? "未能生成可信的长截图；原始截图未作为 MCP 结果返回。",
                        diagnostics: mirroringPageDiagnostics(for: pageCapture.sequence)
                    )
                )
                iphonePageBridgeLog(
                    requestID,
                    "MCP page capture failed stitching frames=\(pageCapture.sequence.frames.count) steps=\(pageCapture.sequence.scrollSteps.count) stop=\(pageCapture.sequence.stopReason.code)"
                )
                return
            }
            guard let png = NSBitmapImageRep(cgImage: stitched.cgImage)
                .representation(using: .png, properties: [:]) else {
                await reportMirroringPageFailure(
                    requestID,
                    error: BridgeCaptureError(code: "png_encoding_failed", message: "无法将长截图编码为 PNG。")
                )
                return
            }
            guard png.count <= maximumMirroringFrameBytes else {
                await reportMirroringPageFailure(
                    requestID,
                    error: BridgeCaptureError(code: "image_too_large", message: "长截图超过 MCP 传输大小限制，未降低分辨率。")
                )
                return
            }

            let quality = stitched.quality
            var warnings = quality.unconfirmedFrames.map {
                "第 \($0.frameIndex + 1) 帧未确认：\($0.reason)"
            }
            if pageCapture.sequence.stopReason != .probableBottom {
                warnings.insert(pageCapture.sequence.stopReason.description, at: 0)
            }
            if quality.completeness == .partial, warnings.isEmpty {
                warnings.append("长截图仅包含已验证的可靠部分。")
            }

            let formatter = ISO8601DateFormatter()
            await reportMirroringPageResult(
                requestID,
                imageBase64: png.base64EncodedString(),
                metadata: [
                    "source_type": "iphone_mirroring_scroll_capture",
                    "capture_type": "scrolling_screenshot",
                    "captured_at": formatter.string(from: pageCapture.sequence.frames.last?.capturedAt ?? .now),
                    "width": stitched.cgImage.width,
                    "height": stitched.cgImage.height,
                    "byte_size": png.count,
                    "input_frame_count": quality.inputFrameCount,
                    "stitched_frame_count": quality.stitchedFrameCount,
                    "capture_stop_reason": pageCapture.sequence.stopReason.code,
                    "completeness": quality.completeness.rawValue,
                    "warnings": warnings,
                    "capture_start_position": "current_iphone_mirroring_position",
                ]
            )
            iphonePageBridgeLog(
                requestID,
                "MCP page capture completed frames=\(quality.inputFrameCount) stitched=\(quality.stitchedFrameCount) stop=\(pageCapture.sequence.stopReason.code)"
            )
        } catch let error as MirroringPageCaptureService.CaptureError {
            iphonePageBridgeLog(requestID, "MCP page capture failed error=\(error.localizedDescription)")
            await reportMirroringPageFailure(requestID, error: mirroringPageCaptureError(for: error))
        } catch let error as MirroringScrollError {
            iphonePageBridgeLog(requestID, "MCP page capture failed error=\(error.localizedDescription)")
            let code: String
            switch error {
            case .mirroringActivationFailed:
                code = "mirroring_activation_failed"
            default:
                code = "scroll_capture_failed"
            }
            await reportMirroringPageFailure(
                requestID,
                error: BridgeCaptureError(
                    code: code,
                    message: error.localizedDescription
                )
            )
        } catch {
            iphonePageBridgeLog(requestID, "MCP page capture failed error=\(error.localizedDescription)")
            await reportMirroringPageFailure(
                requestID,
                error: BridgeCaptureError(code: "capture_failed", message: error.localizedDescription)
            )
        }
    }

    private func mirroringPageDiagnostics(
        for sequence: MirroringScrollService.SequenceResult
    ) -> [String: Any] {
        [
            "frame_count": sequence.frames.count,
            "scroll_step_count": sequence.scrollSteps.count,
            "stop_reason": sequence.stopReason.code,
            "scroll_steps": sequence.scrollSteps.map { step in
                [
                    "attempt": step.attemptIndex,
                    "image_difference": step.imageDifference,
                    "page_changed": step.pageChanged,
                    "estimated_displacement": step.estimatedVerticalDisplacement.map { $0 as Any } ?? (NSNull() as Any),
                ]
            },
        ]
    }

    private func mirroringCaptureError(for state: MirroringWindowService.State) -> BridgeCaptureError {
        switch state {
        case .screenRecordingPermissionRequired:
            return .init(code: "screen_recording_permission_required", message: "JobPipeline 尚未获得屏幕录制权限。")
        case .mirroringNotRunning:
            return .init(code: "mirroring_not_running", message: "iPhone Mirroring 未启动。")
        case .mirroringNotConnected:
            return .init(code: "mirroring_window_unavailable", message: "未检测到可用的 iPhone Mirroring 窗口。")
        case let .windowUnavailable(_, reason):
            return .init(code: "mirroring_window_unavailable", message: "镜像窗口当前不可捕获：\(reason)")
        case .windowAvailable:
            return .init(code: "capture_failed", message: "无法截取 iPhone Mirroring 画面。")
        }
    }

    private func mirroringPageCaptureError(
        for error: MirroringPageCaptureService.CaptureError
    ) -> BridgeCaptureError {
        switch error {
        case .captureInProgress:
            return .init(code: "capture_in_progress", message: error.localizedDescription)
        case let .windowUnavailable(state):
            return mirroringCaptureError(for: state)
        }
    }

    private func readErrorCode(_ error: ApplicationReadError) -> String {
        switch error {
        case .noOpenProject: return "no_open_project"
        case .notFound: return "not_found"
        }
    }

    private func inboxReadErrorCode(_ error: InboxReadError) -> String {
        switch error {
        case .noOpenProject: return "no_open_project"
        case .notFound: return "not_found"
        }
    }

    private func careerContextReadErrorCode(_ error: CareerContextReadError) -> String {
        switch error {
        case .noOpenProject: return "no_project_open"
        case .migrationRequired: return "migration_required"
        case .notInitialized: return "not_initialized"
        }
    }

    private func creationErrorCode(_ error: ProjectWriteError) -> String {
        switch error {
        case .permissionDenied: return "permission_denied"
        case .unsavedApplicationChanges: return "unsaved_changes"
        case let .invalidData(message): return message.hasPrefix("migration_required:") ? "migration_required" : "schema_validation_failed"
        case .writeFailed: return "write_failed"
        default: return "project_write_failed"
        }
    }

    private func handleSafariTabLocation(requestID: String, request: [String: Any]) async {
        guard let callbackToken = request["callbackToken"] as? String,
              let deadlineMs = request["deadlineMs"] as? Double else { return }
        func isCurrent() -> Bool { Date().timeIntervalSince1970 * 1_000 < deadlineMs }

        let url: String
        do {
            guard isCurrent() else { throw SafariTabLocationError.timeout }
            guard let payload = request["payload"] as? [String: Any],
                  let inboxID = payload["inbox_id"] as? String,
                  let expectedProjectID = payload["expected_project_id"] as? String,
                  let expectedRevision = payload["expected_inbox_revision"] as? String else {
                throw SafariTabLocationError.invalidRequest
            }
            guard let projectStore else { throw SafariTabLocationError.noOpenProject }
            let source = try Self.validatedSafariTabURL(
                projectID: projectStore.mcpProjectMetadata().projectID,
                expectedProjectID: expectedProjectID, expectedRevision: expectedRevision
            ) {
                try projectStore.inboxItem(id: inboxID)
            }
            // Dispatch can launch Safari when it is closed. A locator needs an existing window.
            guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").contains(where: { !$0.isTerminated }) else {
                throw SafariTabLocationError.safariUnavailable
            }
            guard isCurrent() else { throw SafariTabLocationError.timeout }
            url = source
        } catch {
            let status = (error as? SafariTabLocationError)?.rawValue
                ?? ((error as? InboxReadError) == .noOpenProject ? "no_open_project" : "inbox_not_found")
            await reportSafariTabLocationFailure(requestID, callbackToken: callbackToken, status: status)
            return
        }

        SFSafariApplication.dispatchMessage(
            withName: "locateBossJobTab", toExtensionWithIdentifier: extensionIdentifier,
            userInfo: ["requestId": requestID, "url": url, "deadlineMs": deadlineMs, "callbackToken": callbackToken]
        ) { error in
            guard error != nil else { return }
            Task { @MainActor in
                await self.reportSafariTabLocationFailure(requestID, callbackToken: callbackToken, status: "extension_unavailable")
            }
        }
    }

    enum SafariTabLocationError: String, Error {
        case timeout
        case invalidRequest = "invalid_request"
        case noOpenProject = "no_open_project"
        case projectMismatch = "project_mismatch"
        case revisionConflict = "inbox_revision_conflict"
        case invalidSourceURL = "invalid_source_url"
        case safariUnavailable = "safari_unavailable"
    }

    static func validatedSafariTabURL(
        projectID: String?, expectedProjectID: String, expectedRevision: String,
        readInbox: () throws -> InboxDetailResponse
    ) throws -> String {
        guard let projectID else { throw SafariTabLocationError.noOpenProject }
        guard projectID == expectedProjectID else { throw SafariTabLocationError.projectMismatch }
        let detail = try readInbox()
        guard detail.project.projectID == expectedProjectID else { throw SafariTabLocationError.projectMismatch }
        guard detail.revision == expectedRevision else { throw SafariTabLocationError.revisionConflict }
        guard let source = detail.inboxItem.posting.metadata.sourceURL, isBossJobDetailURL(source) else {
            throw SafariTabLocationError.invalidSourceURL
        }
        return source
    }

    private static func isBossJobDetailURL(_ value: String) -> Bool {
        guard let components = URLComponents(string: value), components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), host == "zhipin.com" || host.hasSuffix(".zhipin.com"),
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              let jobID = InboxApplicationHistoryMatchService.bossJobID(from: value),
              jobID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return false }
        let path = components.percentEncodedPath
        return ["/job_detail/", "/mpa/html/weijd/weijd-job/"].contains { prefix in
            path == prefix + jobID || path == prefix + jobID + ".html"
        }
    }

    private func reportSafariTabLocationFailure(_ requestID: String, callbackToken: String, status: String) async {
        let url = endpoint.deletingLastPathComponent().appending(path: "safari-tab-locator/result")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "requestId": requestID, "callbackToken": callbackToken, "result": ["status": status],
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    private func isAllowedBossURL(_ value: String) -> Bool {
        guard let url = URL(string: value), url.scheme == "https", let host = url.host else { return false }
        return host == "zhipin.com" || host.hasSuffix(".zhipin.com")
    }

    private func reportState(_ requestID: String, state: String, detail: String = "") async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/state") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["requestId": requestID, "state": state, "detail": detail])
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportApplicationResult(_ requestID: String, outcome: ApplicationCreationOutcome? = nil, error: BridgeCreationError? = nil) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/application-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": outcome != nil]
        if let outcome,
           let data = try? JSONEncoder().encode(outcome),
           let encoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["result"] = encoded.merging(["ok": true]) { _, new in new }
        }
        if let error { body["error"] = ["code": error.code, "message": error.message] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportCareerDocumentResult(_ requestID: String, result: CareerDocumentMCPResponse) async throws {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/application-read-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try JSONEncoder().encode(CareerDocumentBridgeResult(requestId: requestID, result: result))
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportApplicationReadResult<T: Encodable>(_ requestID: String, result: T) async throws {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/application-read-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": true]
        if let data = try? JSONEncoder().encode(result),
           let encoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["result"] = encoded
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportApplicationUpdateResult(_ requestID: String, outcome: ApplicationUpdateOutcome? = nil, error: BridgeCreationError? = nil) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/application-update-result"), let bridgeToken else { return }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": outcome != nil]
        if let outcome, let data = try? JSONEncoder().encode(outcome), let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { body["result"] = result.merging(["ok": true]) { _, new in new } }
        if let error { body["error"] = ["code": error.code, "message": error.message] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body); _ = try? await URLSession.shared.data(for: request)
    }

    private func reportCareerContextInitializationResult(
        _ requestID: String,
        outcome: CareerContextInitializationOutcome? = nil,
        error: BridgeCreationError? = nil
    ) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/career-context-initialization-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": outcome != nil]
        if let outcome,
           let data = try? JSONEncoder().encode(outcome),
           let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["result"] = result
        }
        if let error { body["error"] = ["code": error.code, "message": error.message] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportInboxConversionResult(_ requestID: String, outcome: SQLiteInboxConversionOutcome? = nil, error: BridgeCreationError? = nil) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/inbox-conversion-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": outcome != nil]
        if let outcome,
           let data = try? JSONEncoder().encode(outcome),
           let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["result"] = result
        }
        if let error { body["error"] = ["code": error.code, "message": error.message] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportInboxDeletionResult(_ requestID: String, outcome: SQLiteInboxBulkDeletionOutcome? = nil, error: BridgeCreationError? = nil) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/inbox-deletion-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var body: [String: Any] = ["requestId": requestID, "ok": outcome != nil]
        if let outcome,
           let data = try? JSONEncoder().encode(outcome),
           let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body["result"] = result
        }
        if let error { body["error"] = ["code": error.code, "message": error.message] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportApplicationReadFailure(_ requestID: String, error: BridgeReadError) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/application-read-result"), let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "requestId": requestID,
            "ok": false,
            "error": ["code": error.code, "message": error.message],
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportMirroringFrameResult(
        _ requestID: String,
        imageBase64: String,
        metadata: [String: Any]
    ) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/mirroring-frame-result"),
              let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "requestId": requestID,
            "ok": true,
            "metadata": metadata,
            "image_base64": imageBase64,
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportMirroringFrameFailure(_ requestID: String, error: BridgeCaptureError) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/mirroring-frame-result"),
              let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "requestId": requestID,
            "ok": false,
            "error": ["code": error.code, "message": error.message],
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportMirroringPageResult(
        _ requestID: String,
        imageBase64: String,
        metadata: [String: Any]
    ) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/mirroring-page-result"),
              let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "requestId": requestID,
            "ok": true,
            "metadata": metadata,
            "image_base64": imageBase64,
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    private func reportMirroringPageFailure(_ requestID: String, error: BridgeCaptureError) async {
        guard let url = URL(string: "http://127.0.0.1:3333/internal/mirroring-page-result"),
              let bridgeToken else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(bridgeToken, forHTTPHeaderField: "X-JobPipeline-Bridge-Token")
        var errorBody: [String: Any] = ["code": error.code, "message": error.message]
        if let diagnostics = error.diagnostics { errorBody["diagnostics"] = diagnostics }
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "requestId": requestID,
            "ok": false,
            "error": errorBody,
        ])
        _ = try? await URLSession.shared.data(for: request)
    }
}

private struct BridgeCreationError {
    let code: String
    let message: String
}

private struct BridgeReadError {
    let code: String
    let message: String
}

private struct BridgeCaptureError {
    let code: String
    let message: String
    let diagnostics: [String: Any]?

    init(code: String, message: String, diagnostics: [String: Any]? = nil) {
        self.code = code
        self.message = message
        self.diagnostics = diagnostics
    }
}

private func iphonePageBridgeLog(_ requestID: String, _ message: String) {
    NSLog("[iPhonePage][%@] %@", requestID, message)
}

private struct ApplicationIDRequest: Decodable {
    let applicationID: String

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
    }
}
