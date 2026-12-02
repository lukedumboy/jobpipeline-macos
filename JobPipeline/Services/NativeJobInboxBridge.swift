import Foundation
import os
import Combine

/// Receives v2 save requests from the native Safari extension.
/// It deliberately owns no project path: all persistence stays inside the
/// currently opened, security-scoped ProjectStore.
@MainActor
final class NativeJobInboxBridge: ObservableObject {
    private let fileManager: FileManager
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.example.JobPipeline",
        category: "JobCaptureTrace"
    )
    private weak var projectStore: ProjectStore?
    private var isStarted = false

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func start(projectStore: ProjectStore) {
        guard !isStarted else { return }
        self.projectStore = projectStore
        guard let containerURL = NativeJobInboxIPC.containerURL(fileManager: fileManager) else {
            trace(stage: "inbox_bridge_unavailable", operationID: nil, status: "failure", errorCode: "app_group_unavailable")
            return
        }
        do {
            try NativeJobInboxIPC.prepareDirectories(in: containerURL, fileManager: fileManager)
            let observer = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                observer,
                Self.requestNotificationReceived,
                NativeJobInboxIPC.requestNotification as CFString,
                nil,
                .deliverImmediately
            )
            isStarted = true
            trace(stage: "inbox_bridge_started", operationID: nil, status: "success")
        } catch {
            trace(stage: "inbox_bridge_unavailable", operationID: nil, status: "failure", errorCode: "app_group_prepare_failed")
        }
    }

    deinit {
        guard isStarted else { return }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            nil,
            nil
        )
    }

    private static let requestNotificationReceived: CFNotificationCallback = { _, observer, _, _, _ in
        guard let observer else { return }
        let bridge = Unmanaged<NativeJobInboxBridge>.fromOpaque(observer).takeUnretainedValue()
        Task { @MainActor in
            bridge.processPendingRequests()
        }
    }

    private func processPendingRequests() {
        guard let containerURL = NativeJobInboxIPC.containerURL(fileManager: fileManager) else {
            trace(stage: "inbox_request_received", operationID: nil, status: "failure", errorCode: "app_group_unavailable")
            return
        }
        let directory = containerURL.appendingPathComponent("NativeJobInbox/requests", isDirectory: true)
        guard let requestURLs = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for requestURL in requestURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            processRequest(at: requestURL, containerURL: containerURL)
        }
    }

    private func processRequest(at requestURL: URL, containerURL: URL) {
        guard requestURL.pathExtension == "json",
              let operationID = requestURL.deletingPathExtension().lastPathComponent.nilIfEmpty,
              UUID(uuidString: operationID) != nil else {
            try? fileManager.removeItem(at: requestURL)
            return
        }

        let result: NativeJobInboxSaveResult
        do {
            let request = try JSONDecoder().decode(NativeJobInboxSaveRequest.self, from: Data(contentsOf: requestURL))
            guard request.protocolVersion == NativeJobInboxIPC.protocolVersion else {
                throw NativeJobInboxBridgeError.unsupportedProtocolVersion
            }
            guard request.operationID == operationID else {
                throw NativeJobInboxBridgeError.invalidRequest
            }
            trace(stage: "inbox_save_request_received", operationID: operationID, status: "success")
            result = save(request: request)
        } catch let error as NativeJobInboxBridgeError {
            result = failureResult(operationID: operationID, error: error)
        } catch {
            result = failureResult(operationID: operationID, error: .invalidRequest)
        }

        write(result: result, operationID: operationID, containerURL: containerURL)
        try? fileManager.removeItem(at: requestURL)
    }

    private func save(request: NativeJobInboxSaveRequest) -> NativeJobInboxSaveResult {
        let operationID = request.operationID
        guard let projectStore else {
            return failureResult(operationID: operationID, error: .noOpenProject)
        }
        switch projectStore.inboxWriteAvailability {
        case .noOpenProject:
            return failureResult(operationID: operationID, error: .noOpenProject)
        case .readOnly:
            return failureResult(operationID: operationID, error: .projectReadOnly)
        case .unavailable:
            return failureResult(operationID: operationID, error: .workspaceUnavailable)
        case .writable:
            break
        }

        trace(stage: "inbox_write_started", operationID: operationID, status: "waiting")
        do {
            let outcome = try projectStore.createInboxItem(
                request: InboxCreateRequest(
                    captureSource: .safariDOM,
                    posting: applicationPosting(from: request.posting),
                    collectionStatus: .collected,
                    applicationID: nil,
                    capturedAt: request.capturedAt
                )
            )
            let result = NativeJobInboxSaveResult(
                protocolVersion: NativeJobInboxIPC.protocolVersion,
                operationID: operationID,
                status: outcome.created ? .created : (outcome.didMutate ? .enriched : .existing),
                inboxID: outcome.inboxID,
                similarInboxIDs: outcome.similarInboxIDs,
                errorCode: nil,
                message: outcome.created ? "已保存到 Job Inbox。" : "该岗位已在 Job Inbox 中。",
                enrichedFields: outcome.enrichedFields,
                conflictingFields: outcome.conflictingFields
            )
            trace(stage: "inbox_write_completed", operationID: operationID, status: "success")
            return result
        } catch let error as InboxWriteError {
            trace(stage: "inbox_write_completed", operationID: operationID, status: "failure", errorCode: errorCode(for: error))
            return NativeJobInboxSaveResult(
                protocolVersion: NativeJobInboxIPC.protocolVersion,
                operationID: operationID,
                status: .failed,
                inboxID: nil,
                similarInboxIDs: [],
                errorCode: errorCode(for: error),
                message: error.localizedDescription
            )
        } catch {
            trace(stage: "inbox_write_completed", operationID: operationID, status: "failure", errorCode: "write_failed")
            return failureResult(operationID: operationID, error: .writeFailed)
        }
    }

    private func write(result: NativeJobInboxSaveResult, operationID: String, containerURL: URL) {
        do {
            let resultURL = NativeJobInboxIPC.resultURL(operationID: operationID, in: containerURL)
            let data = try JSONEncoder().encode(result)
            try data.write(to: resultURL, options: .atomic)
            trace(stage: "inbox_result_returned", operationID: operationID, status: result.status == .failed ? "failure" : "success", errorCode: result.errorCode)
            NativeJobInboxIPC.postDarwinNotification(NativeJobInboxIPC.resultNotification)
        } catch {
            trace(stage: "inbox_result_return_failed", operationID: operationID, status: "failure", errorCode: "result_write_failed")
        }
    }

    private func applicationPosting(from posting: NativeJobInboxPosting) -> ApplicationPosting {
        ApplicationPosting(
            job: PostedJob(
                title: posting.job.title,
                salaryText: posting.job.salaryText,
                locationText: posting.job.locationText,
                experienceText: posting.job.experienceText,
                educationText: posting.job.educationText,
                description: posting.job.description,
                pageTags: posting.job.pageTags
            ),
            company: PostedCompany(
                name: posting.company.name,
                shortName: posting.company.shortName,
                sizeText: posting.company.sizeText,
                industryText: posting.company.industryText,
                financingText: posting.company.financingText
            ),
            recruiter: PostedRecruiter(name: posting.recruiter.name, title: posting.recruiter.title, companyText: posting.recruiter.companyText),
            workplace: PostedWorkplace(addressText: posting.workplace.addressText),
            metadata: PostingMetadata(
                sourceURL: posting.metadata.sourceURL,
                extractedAt: posting.metadata.extractedAt,
                status: posting.metadata.status,
                schemaVersion: posting.metadata.schemaVersion,
                missingFields: posting.metadata.missingFields,
                errors: posting.metadata.errors
            )
        )
    }

    private func failureResult(operationID: String, error: NativeJobInboxBridgeError) -> NativeJobInboxSaveResult {
        trace(stage: "inbox_write_completed", operationID: operationID, status: "failure", errorCode: error.code)
        return NativeJobInboxSaveResult(
            protocolVersion: NativeJobInboxIPC.protocolVersion,
            operationID: operationID,
            status: .failed,
            inboxID: nil,
            similarInboxIDs: [],
            errorCode: error.code,
            message: error.message
        )
    }

    private func errorCode(for error: InboxWriteError) -> String {
        switch error {
        case .permissionDenied: "permission_denied"
        case .staleInbox: "stale_inbox"
        case .itemNotFound: "item_not_found"
        case .invalidData: "validation_error"
        case .writeFailed: "write_failed"
        }
    }

    private func trace(stage: String, operationID: String?, status: String, errorCode: String? = nil) {
        logger.log(
            level: status == "failure" ? .error : .info,
            "[JobCaptureTrace] operationId=\(operationID ?? "", privacy: .public) stage=\(stage, privacy: .public) status=\(status, privacy: .public) errorCode=\(errorCode ?? "", privacy: .public)"
        )
    }
}

private enum NativeJobInboxBridgeError: Error {
    case invalidRequest
    case unsupportedProtocolVersion
    case noOpenProject
    case projectReadOnly
    case workspaceUnavailable
    case writeFailed

    var code: String {
        switch self {
        case .invalidRequest: "invalid_request"
        case .unsupportedProtocolVersion: "unsupported_protocol_version"
        case .noOpenProject: "no_open_project"
        case .projectReadOnly: "project_read_only"
        case .workspaceUnavailable: "workspace_unavailable"
        case .writeFailed: "write_failed"
        }
    }

    var message: String {
        switch self {
        case .invalidRequest: "保存请求无效。"
        case .unsupportedProtocolVersion: "保存协议版本不匹配，请更新 Safari 扩展与 JobPipeline。"
        case .noOpenProject: "请先在 JobPipeline 中打开一个项目。"
        case .projectReadOnly: "当前项目没有写入权限。"
        case .workspaceUnavailable: ProjectError.workspaceUnavailable.localizedDescription
        case .writeFailed: "保存到 Job Inbox 失败，请重试。"
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
