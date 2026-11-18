import Combine
import Darwin
import Foundation

@MainActor
final class MCPServerManager: ObservableObject {
    enum Status: Equatable { case stopped, starting, running, stopping, error(String), portOccupied }
    enum LogLevel: String, CaseIterable { case info = "Info", warning = "Warning", error = "Error" }
    struct LogEntry: Identifiable { let id = UUID(); let timestamp = Date(); let level: LogLevel; let text: String; let requestID: String? }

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
            status = .error("未找到内置 Node runtime。"); return
        }
        let server = resources.appending(path: "server.js")
        guard FileManager.default.fileExists(atPath: server.path(percentEncoded: false)) else { appendLifecycleDiagnostic("start returned early: bundled server.js is unavailable"); status = .error("未找到内置 MCP Server。"); return }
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
                else { self?.status = .error("MCP Server 意外退出（状态码 \(terminated.terminationStatus)）。") }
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
            status = .error("无法启动 MCP Server：\(error.localizedDescription)")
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
            let range = sanitized.range(of: #"\[extract:([^\]]+)\]"#, options: .regularExpression)
            let requestID = range.map { String(sanitized[$0]).dropFirst("[extract:".count).dropLast() }.map(String.init)
            logs.append(LogEntry(level: level, text: sanitized, requestID: requestID))
            detail = sanitized
        }
        if logs.count > 1_000 { logs.removeFirst(logs.count - 1_000) }
    }

    private func logLevel(for line: String) -> LogLevel {
        let lower = line.lowercased()

        if lower.contains("level=error") { return .error }
        if lower.contains("level=warn") || lower.contains("level=warning") { return .warning }
        if lower.contains("level=info") || lower.contains("level=debug") { return .info }

        if lower.contains("native_dispatch_failed") ||
            lower.contains("result_received failure") ||
            lower.contains("extraction_failed") {
            return .error
        }
        if lower.contains("native_dispatched") { return .info }
        if lower.hasSuffix(" timeout") || lower.contains("] timeout") { return .warning }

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
            self?.intentionalStop = true; task.terminate(); self?.status = .error("MCP Server 未在预期时间内就绪。")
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
