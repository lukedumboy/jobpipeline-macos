import Foundation
import SafariServices
import Combine

@MainActor
final class SafariMCPBridge: ObservableObject {
    private let endpoint = URL(string: "http://127.0.0.1:3333/internal/next")!
    private let extensionIdentifier = "com.example.JobPipeline.JobPipelineSafariExtension"
    private var task: Task<Void, Never>?
    private weak var projectStore: ProjectStore?
    private var bridgeToken: String?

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
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let requestID = request["requestId"] as? String else { return }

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

            if let readType = request["type"] as? String,
               readType == "search_applications" || readType == "get_application" {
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
            switch error { case .applicationNotFound: code = "not_found"; case .staleApplication: code = "conflict"; case .unsavedApplicationChanges: code = "unsaved_changes"; case .permissionDenied: code = "unauthorized"; case .invalidData: code = "validation_error"; default: code = "update_failed" }
            await reportApplicationUpdateResult(requestID, error: BridgeCreationError(code: code, message: error.localizedDescription))
        } catch { await reportApplicationUpdateResult(requestID, error: BridgeCreationError(code: "update_failed", message: error.localizedDescription)) }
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
            case "search_applications":
                let request = try JSONDecoder().decode(ApplicationSearchRequest.self, from: data)
                try await reportApplicationReadResult(requestID, result: projectStore.searchApplications(request: request))
            case "get_application":
                let request = try JSONDecoder().decode(ApplicationIDRequest.self, from: data)
                try await reportApplicationReadResult(requestID, result: projectStore.application(id: request.applicationID))
            default:
                await reportApplicationReadFailure(requestID, error: BridgeReadError(code: "invalid_request", message: "未知的读取请求类型。"))
            }
        } catch let error as ApplicationReadError {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: readErrorCode(error), message: error.localizedDescription))
        } catch {
            await reportApplicationReadFailure(requestID, error: BridgeReadError(code: "invalid_request", message: error.localizedDescription))
        }
    }

    private func readErrorCode(_ error: ApplicationReadError) -> String {
        switch error {
        case .noOpenProject: return "no_open_project"
        case .notFound: return "not_found"
        }
    }

    private func creationErrorCode(_ error: ProjectWriteError) -> String {
        switch error {
        case .permissionDenied: return "permission_denied"
        case .unsavedApplicationChanges: return "unsaved_changes"
        case .invalidData: return "schema_validation_failed"
        case .malformedJSONL: return "malformed_project_data"
        case .writeFailed: return "write_failed"
        default: return "project_write_failed"
        }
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
}

private struct BridgeCreationError {
    let code: String
    let message: String
}

private struct BridgeReadError {
    let code: String
    let message: String
}

private struct ApplicationIDRequest: Decodable {
    let applicationID: String

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
    }
}
