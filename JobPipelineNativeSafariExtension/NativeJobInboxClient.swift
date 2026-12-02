import Foundation

@MainActor
final class NativeJobInboxClient {
    enum TransportError: LocalizedError {
        case appGroupUnavailable
        case requestWriteFailed
        case responseTimeout
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .appGroupUnavailable: String(localized: "inbox.transport.unavailable")
            case .requestWriteFailed: String(localized: "inbox.transport.write")
            case .responseTimeout: String(localized: "inbox.transport.timeout")
            case .invalidResponse: String(localized: "inbox.transport.invalid")
            }
        }
    }

    private let fileManager: FileManager
    private var isObserving = false
    private var pending: [String: (Result<NativeJobInboxSaveResult, TransportError>) -> Void] = [:]

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        startObserving()
    }

    deinit {
        guard isObserving else { return }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            CFNotificationName(NativeJobInboxIPC.resultNotification as CFString),
            nil
        )
    }

    @discardableResult
    func save(
        posting: NativeJobInboxPosting,
        capturedAt: String,
        companyNameSource: String? = nil,
        completion: @escaping (Result<NativeJobInboxSaveResult, TransportError>) -> Void
    ) -> String? {
        guard let containerURL = NativeJobInboxIPC.containerURL(fileManager: fileManager) else {
            completion(.failure(.appGroupUnavailable))
            return nil
        }
        let operationID = UUID().uuidString
        let request = NativeJobInboxSaveRequest(
            protocolVersion: NativeJobInboxIPC.protocolVersion,
            operationID: operationID,
            capturedAt: capturedAt,
            posting: posting,
            companyNameSource: companyNameSource
        )
        do {
            try NativeJobInboxIPC.prepareDirectories(in: containerURL, fileManager: fileManager)
            let requestData = try JSONEncoder().encode(request)
            try requestData.write(to: NativeJobInboxIPC.requestURL(operationID: operationID, in: containerURL), options: .atomic)
            pending[operationID] = completion
            NativeJobInboxIPC.postDarwinNotification(NativeJobInboxIPC.requestNotification)
            scheduleTimeout(for: operationID)
            return operationID
        } catch {
            completion(.failure(.requestWriteFailed))
            return nil
        }
    }

    private func startObserving() {
        guard NativeJobInboxIPC.containerURL(fileManager: fileManager) != nil else { return }
        let observer = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            Self.resultNotificationReceived,
            NativeJobInboxIPC.resultNotification as CFString,
            nil,
            .deliverImmediately
        )
        isObserving = true
    }

    private static let resultNotificationReceived: CFNotificationCallback = { _, observer, _, _, _ in
        guard let observer else { return }
        let client = Unmanaged<NativeJobInboxClient>.fromOpaque(observer).takeUnretainedValue()
        Task { @MainActor in
            client.receiveAvailableResults()
        }
    }

    private func receiveAvailableResults() {
        guard let containerURL = NativeJobInboxIPC.containerURL(fileManager: fileManager) else { return }
        for operationID in Array(pending.keys) {
            let resultURL = NativeJobInboxIPC.resultURL(operationID: operationID, in: containerURL)
            guard fileManager.fileExists(atPath: resultURL.path),
                  let data = try? Data(contentsOf: resultURL) else { continue }
            let completion = pending.removeValue(forKey: operationID)
            try? fileManager.removeItem(at: resultURL)
            guard let completion else { continue }
            // Results must use the same v2 protocol as the save request.
            guard let result = try? JSONDecoder().decode(NativeJobInboxSaveResult.self, from: data),
                  result.protocolVersion == NativeJobInboxIPC.protocolVersion,
                  result.operationID == operationID else {
                completion(.failure(.invalidResponse))
                continue
            }
            completion(.success(result))
        }
    }

    private func scheduleTimeout(for operationID: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let completion = self?.pending.removeValue(forKey: operationID) else { return }
            completion(.failure(.responseTimeout))
        }
    }
}
