import Combine
import Darwin
import Foundation

@MainActor
final class MCPServerManager: ObservableObject {
    enum Status: Equatable { case stopped, starting, running, stopping, error(String), portOccupied }
    enum LogLevel: String, CaseIterable { case info = "Info", warning = "Warning", error = "Error" }
    enum RequestStatus: String, CaseIterable, Equatable {
        case queued
        case claimed
        case running
        case success
        case failure
        case timeout
        case unconfirmed
    }

    struct LogEntry: Identifiable, Equatable {
        let id: UUID
        let timestamp: Date
        let level: LogLevel
        let text: String
        let requestID: String?
        let tool: String?
        let stage: String?
        let status: RequestStatus?
        let durationMs: Int?

        init(
            id: UUID = UUID(),
            timestamp: Date = Date(),
            level: LogLevel,
            text: String,
            requestID: String? = nil,
            tool: String? = nil,
            stage: String? = nil,
            status: RequestStatus? = nil,
            durationMs: Int? = nil
        ) {
            self.id = id
            self.timestamp = timestamp
            self.level = level
            self.text = text
            self.requestID = requestID
            self.tool = tool
            self.stage = stage
            self.status = status
            self.durationMs = durationMs
        }
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var detail = ""
    @Published private(set) var logs: [LogEntry] = []

    let address = "http://127.0.0.1:3333"
    /// A per-launch capability used only between this App and its bundled Node
    /// process. It is never persisted, logged, or sent to Safari.
    let bridgeToken = UUID().uuidString
    private var process: Process?
    private var managedStandardInput: Pipe?
    private var intentionalStop = false
    private var pendingRestart = false
    private var partialLogLine = ""
    private var startedAt: Date?

    var processID: Int32? { process?.isRunning == true ? process?.processIdentifier : nil }
    var runningSince: Date? { process?.isRunning == true ? startedAt : nil }

    func start() {
        appendLifecycleDiagnostic("start entered")
        guard process == nil else { appendLifecycleDiagnostic("start returned early: manager process is not nil"); return }
        guard !isPortOccupied() else { appendLifecycleDiagnostic("start returned early: port is occupied"); status = .portOccupied; detail = "127.0.0.1:3333 已被外部进程占用。"; return }
        guard let resources = Bundle.main.resourceURL?.appending(path: "JobPipelineMCP"),
              FileManager.default.isExecutableFile(atPath: resources.appending(path: "Runtime/node/bin/node").path(percentEncoded: false)) else {
            appendLifecycleDiagnostic("start returned early: bundled Node runtime is unavailable")
            status = .error(String(localized: "mcp.error.nodeMissing")); return
        }
        let server = resources.appending(path: "server.js")
        guard FileManager.default.fileExists(atPath: server.path(percentEncoded: false)) else { appendLifecycleDiagnostic("start returned early: bundled server.js is unavailable"); status = .error(String(localized: "mcp.error.serverMissing")); return }
        let task = Process()
        task.executableURL = resources.appending(path: "Runtime/node/bin/node")
        task.arguments = [server.path(percentEncoded: false)]
        task.currentDirectoryURL = resources
        task.environment = ProcessInfo.processInfo.environment.merging([
            "NODE_ENV": "production",
            "JOBPIPELINE_APP_MANAGED": "1",
            "JOBPIPELINE_BRIDGE_TOKEN": bridgeToken
        ]) { _, new in new }
        let input = Pipe()
        task.standardInput = input
        let output = Pipe(); task.standardOutput = output; task.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(data: handle.availableData, encoding: .utf8) ?? ""
            guard !text.isEmpty else { return }
            DispatchQueue.main.async { self?.appendLog(text) }
        }
        intentionalStop = false; process = task; managedStandardInput = input; status = .starting; detail = "正在启动内置 MCP Server…"; startedAt = Date()
        task.terminationHandler = { [weak self, weak task] terminated in
            let handlerTimestamp = Self.lifecycleTimestamp()
            DispatchQueue.main.async {
                let matches = self?.process === task
                self?.appendLifecycleDiagnostic("terminationHandler received ts=\(handlerTimestamp) reason=\(terminated.terminationReason) status=\(terminated.terminationStatus) self.process===task=\(matches)", observedProcess: task)
                guard matches == true else {
                    self?.appendLifecycleDiagnostic("terminationHandler main-thread cleanup skipped: task no longer matches manager process", observedProcess: task)
                    return
                }
                self?.appendLifecycleDiagnostic("terminationHandler main-thread cleanup began", observedProcess: task)
                self?.process = nil
                self?.closeManagedStandardInput()
                output.fileHandleForReading.readabilityHandler = nil
                if self?.intentionalStop == true { self?.status = .stopped; self?.detail = "已停止。" }
                else { self?.status = .error(String(localized: "mcp.error.exited", defaultValue: "MCP Server exited unexpectedly (status: \(Int(terminated.terminationStatus))).")) }
                let shouldRestart = self?.pendingRestart == true
                if shouldRestart {
                    self?.pendingRestart = false
                    self?.appendLifecycleDiagnostic("terminationHandler consumed pending restart after cleanup", observedProcess: task)
                }
                self?.appendLifecycleDiagnostic("terminationHandler main-thread cleanup completed", observedProcess: task)
                if shouldRestart {
                    self?.appendLifecycleDiagnostic("terminationHandler calling start for pending restart", observedProcess: task)
                    self?.start()
                }
            }
        }
        do {
            try task.run()
            appendLifecycleDiagnostic("start task.run succeeded", observedProcess: task)
            waitForHealth(of: task)
        } catch {
            appendLifecycleDiagnostic("start task.run failed: \(error.localizedDescription)", observedProcess: task)
            closeManagedStandardInput()
            process = nil
            status = .error(String(localized: "mcp.error.launch", defaultValue: "Could not start MCP Server: \(error.localizedDescription)"))
        }
    }

    func stop() {
        appendLifecycleDiagnostic("stop entered")
        if pendingRestart {
            pendingRestart = false
            appendLifecycleDiagnostic("stop canceled pending restart")
        }
        requestStop()
    }

    private func requestStop() {
        guard let process else { appendLifecycleDiagnostic("stop returned: manager process is nil"); if status != .portOccupied { status = .stopped }; return }
        intentionalStop = true
        status = .stopping
        appendLifecycleDiagnostic("stop requesting stdin writer close", observedProcess: process)
        closeManagedStandardInput()
        appendLifecycleDiagnostic("stop request completed", observedProcess: process)
    }

    func restart() {
        appendLifecycleDiagnostic("restart entered")
        guard process != nil else { appendLifecycleDiagnostic("restart found manager process nil; calling start immediately"); start(); return }
        pendingRestart = true
        appendLifecycleDiagnostic("restart marked pending; requesting stop")
        requestStop()
    }

    func clearDisplayedLogs() { logs.removeAll(keepingCapacity: true) }

    private func closeManagedStandardInput() {
        guard let input = managedStandardInput else { appendLifecycleDiagnostic("stdin writer close skipped: no managed pipe"); return }
        appendLifecycleDiagnostic("stdin writer close began")
        managedStandardInput = nil
        input.fileHandleForWriting.closeFile()
        appendLifecycleDiagnostic("stdin writer close completed")
    }

    nonisolated private static func lifecycleTimestamp() -> String {
        String(format: "%.3f", Date().timeIntervalSince1970)
    }

    private func appendLifecycleDiagnostic(_ message: String, observedProcess: Process? = nil) {
        let observed = observedProcess ?? process
        let pid = observed.map { String($0.processIdentifier) } ?? "nil"
        let isRunning = observed?.isRunning.description ?? "nil"
        let text = "[lifecycle ts=\(Self.lifecycleTimestamp()) pid=\(pid) isRunning=\(isRunning) managerProcessNil=\(process == nil) status=\(String(describing: status))] \(message)"
        logs.append(LogEntry(level: .info, text: text, requestID: nil))
        detail = text
        if logs.count > 1_000 { logs.removeFirst(logs.count - 1_000) }
    }

    private func appendLog(_ chunk: String) {
        partialLogLine += chunk
        let lines = partialLogLine.components(separatedBy: .newlines)
        partialLogLine = lines.last ?? ""
        for line in lines.dropLast() where !line.isEmpty {
            let sanitized = sanitize(line)
            let level = logLevel(for: sanitized)
            let parsed = MCPLogLineParser.parse(line: sanitized)
            logs.append(LogEntry(
                level: level,
                text: sanitized,
                requestID: parsed.requestID,
                tool: parsed.tool,
                stage: parsed.stage,
                status: parsed.status,
                durationMs: parsed.durationMs
            ))
            detail = sanitized
        }
        if logs.count > 1_000 { logs.removeFirst(logs.count - 1_000) }
    }

    private func logLevel(for line: String) -> LogLevel {
        let lower = line.lowercased()

        if lower.contains("level=error") ||
            lower.contains("status=failed") ||
            lower.contains("status=error") {
            return .error
        }
        if lower.contains("level=warn") || lower.contains("level=warning") || lower.contains("status=timeout") {
            return .warning
        }
        if lower.contains("level=info") || lower.contains("level=debug") { return .info }

        if lower.contains("native_dispatch_failed") ||
            lower.contains("result_received failure") ||
            lower.contains("extraction_failed") ||
            lower.contains(" failed") ||
            lower.hasSuffix(" failed") {
            return .error
        }
        if lower.contains("native_dispatched") { return .info }
        if lower.contains("timeout") || lower.contains("timed out") { return .warning }

        if lower.hasPrefix("mcp request failed:") ||
            lower.hasPrefix("http request failed:") ||
            lower.hasPrefix("jobpipeline mcp shutdown failed:") {
            return .error
        }
        if lower.hasPrefix("warning:") { return .warning }
        return .info
    }

    private func sanitize(_ line: String) -> String {
        let withoutQuery = line.replacingOccurrences(of: #"https?://[^\s?]+\?[^\s]+"#, with: "[URL query removed]", options: .regularExpression)
        return withoutQuery.replacingOccurrences(of: #"(?i)(authorization|cookie|token|api[_-]?key)\s*[:=]\s*\S+"#, with: "$1=[redacted]", options: .regularExpression)
    }

    private func waitForHealth(of task: Process) {
        Task { [weak self] in
            for _ in 0..<25 {
                guard task.isRunning else { return }
                if await self?.healthCheck() == true { self?.status = .running; self?.detail = self?.address ?? ""; return }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard task.isRunning else { return }
            self?.intentionalStop = true; task.terminate(); self?.status = .error(String(localized: "mcp.error.healthTimeout"))
        }
    }

    private func healthCheck() async -> Bool {
        guard let url = URL(string: "\(address)/health") else { return false }
        var request = URLRequest(url: url); request.timeoutInterval = 0.5
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func isPortOccupied() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }; defer { close(fd) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_port = in_port_t(3333).bigEndian; address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) { pointer in pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
    }
}

struct MCPParsedLog: Equatable {
    let requestID: String?
    let tool: String?
    let stage: String?
    let status: MCPServerManager.RequestStatus?
    let durationMs: Int?
}

enum MCPLogLineParser {
    private static let unifiedRegex = try? NSRegularExpression(
        pattern: #"^\[mcp:([a-zA-Z0-9_-]+):([^\]]+)\](?:\s+(.*))?$"#
    )
    private static let extractRegex = try? NSRegularExpression(
        pattern: #"^\[extract:([^\]]+)\](?:\s+(.*))?$"#
    )
    private static let createRegex = try? NSRegularExpression(
        pattern: #"^\[create:([^\]]+)\](?:\s+(.*))?$"#
    )
    private static let readRegex = try? NSRegularExpression(
        pattern: #"^\[read:([^\]]+)\](?:\s+(.*))?$"#
    )
    private static let frameRegex = try? NSRegularExpression(
        pattern: #"^\[iphone-frame:([^\]]+)\](?:\s+(.*))?$"#
    )
    private static let pageRegex = try? NSRegularExpression(
        pattern: #"^\[iphone-page:([^\]]+)\](?:\s+(.*))?$"#
    )

    static func parse(line: String) -> MCPParsedLog {
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        // 1. Unified format: [mcp:tool:id] ...
        if let match = matchRegex(unifiedRegex, in: trimmed) {
            let tool = match[1]
            let requestID = match[2]
            let remainder = match.count > 3 ? match[3] : ""
            let stage = remainder.components(separatedBy: .whitespaces).first?.trimmingCharacters(in: .whitespaces)
            let status = parseStatus(from: remainder, stage: stage)
            let durationMs = parseDurationMs(from: remainder)
            return MCPParsedLog(requestID: requestID, tool: tool, stage: stage, status: status, durationMs: durationMs)
        }

        // 2. Legacy [extract:id]
        if let match = matchRegex(extractRegex, in: trimmed) {
            let requestID = match[1]
            let remainder = match.count > 2 ? match[2] : ""
            let stage = remainder.components(separatedBy: .whitespaces).first?.trimmingCharacters(in: .whitespaces)
            let status = parseLegacyExtractStatus(remainder: remainder)
            return MCPParsedLog(requestID: requestID, tool: "extract_boss_job", stage: stage, status: status, durationMs: nil)
        }

        // 3. Legacy [create:id]
        if let match = matchRegex(createRegex, in: trimmed) {
            let requestID = match[1]
            let remainder = match.count > 2 ? match[2] : ""
            let tool = parseLegacyCreateTool(remainder: remainder)
            let stage = remainder.components(separatedBy: .whitespaces).first?.trimmingCharacters(in: .whitespaces)
            let status = parseLegacyCreateStatus(remainder: remainder)
            return MCPParsedLog(requestID: requestID, tool: tool, stage: stage, status: status, durationMs: nil)
        }

        // 4. Legacy [read:id]
        if let match = matchRegex(readRegex, in: trimmed) {
            let requestID = match[1]
            let remainder = match.count > 2 ? match[2] : ""
            let tool = parseLegacyReadTool(remainder: remainder)
            let stage = remainder.components(separatedBy: .whitespaces).first?.trimmingCharacters(in: .whitespaces)
            let status = parseLegacyReadStatus(remainder: remainder)
            return MCPParsedLog(requestID: requestID, tool: tool, stage: stage, status: status, durationMs: nil)
        }

        // 5. Legacy [iphone-frame:id]
        if let match = matchRegex(frameRegex, in: trimmed) {
            let requestID = match[1]
            let remainder = match.count > 2 ? match[2] : ""
            let stage = remainder.components(separatedBy: .whitespaces).first?.trimmingCharacters(in: .whitespaces)
            let status = parseLegacyMirroringStatus(remainder: remainder)
            return MCPParsedLog(requestID: requestID, tool: "capture_current_iphone_frame", stage: stage, status: status, durationMs: nil)
        }

        // 6. Legacy [iphone-page:id]
        if let match = matchRegex(pageRegex, in: trimmed) {
            let requestID = match[1]
            let remainder = match.count > 2 ? match[2] : ""
            let stage = remainder.components(separatedBy: .whitespaces).first?.trimmingCharacters(in: .whitespaces)
            let status = parseLegacyMirroringStatus(remainder: remainder)
            return MCPParsedLog(requestID: requestID, tool: "capture_current_iphone_page", stage: stage, status: status, durationMs: nil)
        }

        // 7. Safari Probe or anything else: excluded from requestRecords
        return MCPParsedLog(requestID: nil, tool: nil, stage: nil, status: nil, durationMs: nil)
    }

    private static func matchRegex(_ regex: NSRegularExpression?, in text: String) -> [String]? {
        guard let regex else { return nil }
        let nsString = text as NSString
        guard let result = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsString.length)) else {
            return nil
        }
        var groups: [String] = []
        for i in 0..<result.numberOfRanges {
            let r = result.range(at: i)
            if r.location != NSNotFound {
                groups.append(nsString.substring(with: r))
            } else {
                groups.append("")
            }
        }
        return groups
    }

    private static func parseStatus(from text: String, stage: String?) -> MCPServerManager.RequestStatus {
        let lower = text.lowercased()
        if lower.contains("status=success") || lower.contains("status=completed") {
            return .success
        }
        if lower.contains("status=failed") || lower.contains("status=error") {
            return .failure
        }
        if lower.contains("status=timeout") {
            return .timeout
        }
        if lower.contains("status=queued") {
            return .queued
        }
        if lower.contains("status=claimed") {
            return .claimed
        }
        if lower.contains("status=running") {
            return .running
        }

        switch stage?.lowercased() {
        case "completed": return .success
        case "failed": return .failure
        case "timeout": return .timeout
        case "queued": return .queued
        case "claimed": return .claimed
        default: return .running
        }
    }

    private static func parseDurationMs(from text: String) -> Int? {
        guard let range = text.range(of: #"elapsed_ms=(\d+)"#, options: .regularExpression) else { return nil }
        let token = text[range].dropFirst("elapsed_ms=".count)
        return Int(token)
    }

    private static func parseLegacyExtractStatus(remainder: String) -> MCPServerManager.RequestStatus {
        let lower = remainder.lowercased()
        if lower.contains("result_received success") || lower == "completed" || lower.hasSuffix(" completed") {
            return .success
        }
        if lower.contains("result_received failure") || lower.contains("native_dispatch_failed") || lower.contains("failed") {
            return .failure
        }
        if lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("queued") {
            return .queued
        }
        if lower.contains("claimed") {
            return .claimed
        }
        return .running
    }

    private static func parseLegacyCreateTool(remainder: String) -> String {
        let lower = remainder.lowercased()
        if lower.contains("inbox_deletion") { return "delete_inbox_items" }
        if lower.contains("conversion") { return "convert_inbox_to_application" }
        if lower.contains("update") { return "update_application" }
        return "create_application"
    }

    private static func parseLegacyCreateStatus(remainder: String) -> MCPServerManager.RequestStatus {
        let lower = remainder.lowercased()
        if lower.contains("completed success") || lower.contains("update_completed") || lower.contains("conversion_completed") || lower.contains("inbox_deletion_completed") || (lower.contains("completed") && !lower.contains("failed")) {
            return .success
        }
        if lower.contains("failed") {
            return .failure
        }
        if lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("queued") {
            return .queued
        }
        if lower.contains("claimed") {
            return .claimed
        }
        return .running
    }

    private static func parseLegacyReadTool(remainder: String) -> String? {
        let lower = remainder.lowercased()
        if lower.contains("search_applications") { return "search_applications" }
        if lower.contains("get_application") { return "get_application" }
        if lower.contains("list_inbox_items") { return "list_inbox_items" }
        if lower.contains("get_inbox_item") { return "get_inbox_item" }
        return nil
    }

    private static func parseLegacyReadStatus(remainder: String) -> MCPServerManager.RequestStatus {
        let lower = remainder.lowercased()
        if lower.contains("completed success") || (lower.contains("completed") && !lower.contains("failed")) {
            return .success
        }
        if lower.contains("failed") {
            return .failure
        }
        if lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("queued") {
            return .queued
        }
        if lower.contains("claimed") {
            return .claimed
        }
        return .running
    }

    private static func parseLegacyMirroringStatus(remainder: String) -> MCPServerManager.RequestStatus {
        let lower = remainder.lowercased()
        if lower.contains("completed") && !lower.contains("failed") {
            return .success
        }
        if lower.contains("failed") {
            return .failure
        }
        if lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("queued") {
            return .queued
        }
        if lower.contains("claimed") {
            return .claimed
        }
        return .running
    }
}
