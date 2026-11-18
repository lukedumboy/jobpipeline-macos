import Combine
import Darwin
import Foundation

@MainActor
final class TunnelManager: ObservableObject {
    enum Status: Equatable {
        case stopped, starting, running, connected, disconnected(String), error(String), managementPortOccupied, stopping
    }
    enum LogLevel: String, CaseIterable { case info = "Info", warning = "Warning", error = "Error" }
    struct LogEntry: Identifiable {
        let id = UUID()
        let timestamp = Date()
        let level: LogLevel
        let stage: String
        let text: String
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var detail = ""
    @Published private(set) var logs: [LogEntry] = []
    @Published private(set) var lastFailureStage: String?
    @Published private(set) var lastConnectedAt: Date?

    let managementAddress = "http://127.0.0.1:38471"
    let runtimeVersion = "0.0.20"
    private let mcpHealthAddress = "http://127.0.0.1:3333/health"
    private let configurationStore: TunnelConfigurationStore
    private var process: Process?
    private var managedStandardInput: Pipe?
    private var readinessTask: Task<Void, Never>?
    private var intentionalStop = false
    private var pendingRestart = false
    private var automaticStartSuppressed = false
    private var terminalFailure: (stage: String, message: String)?
    private var partialLogLine = ""
    private var lastReadiness: String?
    private var startedAt: Date?

    init(configurationStore: TunnelConfigurationStore) {
        self.configurationStore = configurationStore
    }

    var processID: Int32? { process?.isRunning == true ? process?.processIdentifier : nil }
    var runningSince: Date? { process?.isRunning == true ? startedAt : nil }
    var allowsAutomaticStart: Bool { !automaticStartSuppressed }

    func start() {
        appendLifecycleDiagnostic("start entered")
        guard process == nil else { appendLifecycleDiagnostic("start returned early: manager process is not nil"); return }
        terminalFailure = nil
        lastFailureStage = nil
        lastReadiness = nil
        appendLog(.info, stage: "Configuration", "Checking saved Tunnel configuration.")
        configurationStore.refresh()
        if let storageError = configurationStore.storageError {
            appendLifecycleDiagnostic("start returned early: configuration storage error")
            fail(stage: "Configuration Storage", message: storageError)
            return
        }
        guard !configurationStore.tunnelID.isEmpty else {
            appendLifecycleDiagnostic("start returned early: Tunnel ID is not configured")
            fail(stage: "Configuration", message: "Tunnel ID is not configured.")
            return
        }
        guard configurationStore.hasRuntimeAPIKey else {
            appendLifecycleDiagnostic("start returned early: Runtime API Key is unavailable")
            fail(stage: "Keychain", message: "Runtime API Key is not available in Keychain.")
            return
        }
        appendLog(.info, stage: "Configuration", "Tunnel configuration is available.")

        guard !isManagementPortOccupied() else {
            appendLifecycleDiagnostic("start returned early: management port is occupied")
            lastFailureStage = "Management Port"
            status = .managementPortOccupied
            detail = "\(managementAddress) is already used by another process."
            appendLog(.warning, stage: "Management Port", detail)
            return
        }

        status = .starting
        detail = "Checking local MCP Server health."
        appendLog(.info, stage: "MCP Health", "Checking \(mcpHealthAddress).")
        Task { [weak self] in
            guard let self else { return }
            guard await isMCPServerHealthy() else {
                guard case .starting = status else { return }
                fail(stage: "MCP Health", message: "Local MCP Server did not respond at \(mcpHealthAddress).")
                return
            }
            appendLog(.info, stage: "MCP Health", "Local MCP Server is healthy.")
            guard case .starting = status, process == nil else { return }
            launchRuntime()
        }
    }

    func stop() {
        appendLifecycleDiagnostic("stop entered")
        automaticStartSuppressed = true
        if pendingRestart {
            pendingRestart = false
            appendLifecycleDiagnostic("stop canceled pending restart")
        }
        requestStop()
    }

    private func requestStop() {
        readinessTask?.cancel()
        readinessTask = nil
        guard process != nil else {
            appendLifecycleDiagnostic("stop returned: manager process is nil")
            if status != .managementPortOccupied { status = .stopped }
            return
        }
        intentionalStop = true
        status = .stopping
        detail = "Stopping Secure Tunnel."
        appendLog(.info, stage: "Lifecycle", detail)
        appendLifecycleDiagnostic("stop requesting stdin writer close")
        closeManagedStandardInput()
        appendLifecycleDiagnostic("stop request completed")
    }

    func restart() {
        appendLifecycleDiagnostic("restart entered")
        automaticStartSuppressed = true
        guard process != nil else { appendLifecycleDiagnostic("restart found manager process nil; calling start immediately"); start(); return }
        appendLog(.info, stage: "Lifecycle", "Restart requested.")
        pendingRestart = true
        appendLifecycleDiagnostic("restart marked pending; requesting stop")
        requestStop()
    }

    func clearDisplayedLogs() { logs.removeAll(keepingCapacity: true) }

    func recordAutomaticStartFailure(_ message: String) {
        guard allowsAutomaticStart, process == nil, case .stopped = status else { return }
        lastFailureStage = "Automatic Start"
        status = .error(message)
        detail = message
        appendLog(.error, stage: "Automatic Start", message)
    }

    private func launchRuntime() {
        do {
            appendLog(.info, stage: "Runtime Configuration", "Generating non-sensitive runtime configuration.")
            let runtime = try runtimeURL()
            let config = try writeRuntimeConfiguration()
            let apiKey = try configurationStore.runtimeAPIKeyForRuntime()
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = [
                "-c", supervisorScript, "--",
                runtime.path(percentEncoded: false),
                config.path(percentEncoded: false),
                String(ProcessInfo.processInfo.processIdentifier)
            ]
            task.currentDirectoryURL = config.deletingLastPathComponent()
            task.environment = ["CONTROL_PLANE_API_KEY": apiKey]

            let input = Pipe()
            let output = Pipe()
            task.standardInput = input
            task.standardOutput = output
            task.standardError = output
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let text = String(data: handle.availableData, encoding: .utf8) ?? ""
                guard !text.isEmpty else { return }
                DispatchQueue.main.async { self?.recordRuntimeOutput(text) }
            }

            intentionalStop = false
            process = task
            startedAt = Date()
            managedStandardInput = input
            installTerminationHandler(for: task, output: output)
            appendLog(.info, stage: "Supervisor", "Launching bundled tunnel runtime.")
            try task.run()
            appendLifecycleDiagnostic("start task.run succeeded", observedProcess: task)
            detail = "Tunnel runtime launched; waiting for /healthz and /readyz."
            appendLog(.info, stage: "Runtime", detail)
            monitorReadiness(of: task)
        } catch {
            appendLifecycleDiagnostic("start task.run failed: \(error.localizedDescription)")
            closeManagedStandardInput()
            process = nil
            fail(stage: "Runtime Launch", message: "Unable to launch Secure Tunnel: \(error.localizedDescription)")
        }
    }

    private func monitorReadiness(of task: Process) {
        readinessTask?.cancel()
        readinessTask = Task { [weak self, weak task] in
            guard let self, let task else { return }
            var healthSucceeded = false
            for _ in 0..<30 {
                guard !Task.isCancelled, task.isRunning else { return }
                if await isRuntimeEndpointHealthy("healthz") {
                    healthSucceeded = true
                    transitionReadiness("running", status: .running, detail: "Tunnel runtime health check passed; waiting for control-plane connection.")
                    if await isRuntimeEndpointHealthy("readyz") {
                        lastConnectedAt = Date()
                        transitionReadiness("connected", status: .connected, detail: "Secure Tunnel is connected.")
                        break
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled, task.isRunning else { return }
            if !healthSucceeded {
                fail(stage: "Runtime Health", message: "Tunnel runtime did not respond at \(managementAddress)/healthz.", stopRuntime: true)
                return
            }
            if case .connected = status { } else {
                transitionReadiness("disconnected", status: .disconnected("Tunnel runtime is running but not connected to OpenAI."), detail: "Runtime health check passed but /readyz is not ready.")
            }

            while !Task.isCancelled, task.isRunning {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, task.isRunning else { return }
                if await isRuntimeEndpointHealthy("readyz") {
                    if lastReadiness != "connected" { lastConnectedAt = Date() }
                    transitionReadiness("connected", status: .connected, detail: "Secure Tunnel is connected.")
                } else if await isRuntimeEndpointHealthy("healthz") {
                    transitionReadiness("disconnected", status: .disconnected("Tunnel runtime is running but not connected to OpenAI."), detail: "Runtime remains healthy but /readyz is not ready.")
                } else {
                    fail(stage: "Runtime Health", message: "Tunnel runtime stopped responding at \(managementAddress)/healthz.", stopRuntime: true)
                }
            }
        }
    }

    private func transitionReadiness(_ key: String, status: Status, detail: String) {
        self.status = status
        self.detail = detail
        guard lastReadiness != key else { return }
        lastReadiness = key
        appendLog(key == "disconnected" ? .warning : .info, stage: "Readiness", detail)
    }

    private func installTerminationHandler(for task: Process, output: Pipe) {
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
                self?.readinessTask?.cancel()
                self?.readinessTask = nil
                self?.process = nil
                self?.closeManagedStandardInput()
                self?.appendLog(
                    .info,
                    stage: "Supervisor",
                    "Supervisor Process terminated: reason=\(terminated.terminationReason), status=\(terminated.terminationStatus). Draining final stderr/stdout before removing reader."
                )
                let finalData = output.fileHandleForReading.availableData
                if !finalData.isEmpty, let finalText = String(data: finalData, encoding: .utf8) {
                    self?.recordRuntimeOutput(finalText)
                }
                self?.flushRuntimeOutput()
                output.fileHandleForReading.readabilityHandler = nil
                if let failure = self?.terminalFailure {
                    self?.status = .error(failure.message)
                } else if self?.intentionalStop == true {
                    self?.status = .stopped
                    self?.detail = "Secure Tunnel stopped."
                    self?.appendLog(.info, stage: "Lifecycle", "Secure Tunnel stopped.")
                } else {
                    self?.fail(stage: "Runtime Exit", message: "Tunnel runtime exited unexpectedly (status \(terminated.terminationStatus)).")
                }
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
    }

    private func fail(stage: String, message: String, stopRuntime: Bool = false) {
        lastFailureStage = stage
        terminalFailure = process == nil ? nil : (stage, message)
        status = .error(message)
        detail = message
        appendLog(.error, stage: stage, message)
        if stopRuntime { closeManagedStandardInput() }
    }

    private func runtimeURL() throws -> URL {
        guard let runtime = Bundle.main.resourceURL?.appending(path: "TunnelClientRuntime/tunnel-client-runtime"),
              FileManager.default.isExecutableFile(atPath: runtime.path(percentEncoded: false)) else { throw RuntimeError.missingRuntime }
        return runtime
    }

    private func writeRuntimeConfiguration() throws -> URL {
        guard let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw RuntimeError.applicationSupportUnavailable
        }
        let directory = applicationSupport
            .appending(path: "JobPipeline", directoryHint: .isDirectory)
            .appending(path: "SecureMCP", directoryHint: .isDirectory)
            .appending(path: "Runtime", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = directory.appending(path: "tunnel-client.yaml")
        let tunnelID = try yamlString(configurationStore.tunnelID)
        let yaml = """
        config_version: 1
        control_plane:
          tunnel_id: \(tunnelID)
          api_key: env:CONTROL_PLANE_API_KEY
        mcp:
          server_urls:
            - channel: main
              url: http://127.0.0.1:3333/mcp
        health:
          listen_addr: 127.0.0.1:38471
        log:
          level: info
          format: struct-text
        """
        try Data(yaml.utf8).write(to: config, options: .atomic)
        return config
    }

    private func yamlString(_ value: String) throws -> String {
        guard let string = String(data: try JSONEncoder().encode(value), encoding: .utf8) else { throw RuntimeError.invalidConfiguration }
        return string
    }

    private func isMCPServerHealthy() async -> Bool { await isHealthy(urlString: mcpHealthAddress) }
    private func isRuntimeEndpointHealthy(_ path: String) async -> Bool { await isHealthy(urlString: "\(managementAddress)/\(path)") }
    private func isHealthy(urlString: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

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
        appendLog(
            .info,
            stage: "Lifecycle",
            "[lifecycle ts=\(Self.lifecycleTimestamp()) pid=\(pid) isRunning=\(isRunning) managerProcessNil=\(process == nil) status=\(String(describing: status))] \(message)"
        )
    }

    private func recordRuntimeOutput(_ chunk: String) {
        partialLogLine += chunk
        let lines = partialLogLine.components(separatedBy: .newlines)
        partialLogLine = lines.last ?? ""
        for line in lines.dropLast() where !line.isEmpty {
            let sanitized = sanitize(line)
            appendLog(runtimeLogLevel(for: sanitized), stage: "Runtime Output", sanitized)
        }
    }

    private func flushRuntimeOutput() {
        guard !partialLogLine.isEmpty else { return }
        let sanitized = sanitize(partialLogLine)
        appendLog(runtimeLogLevel(for: sanitized), stage: "Runtime Output", sanitized)
        partialLogLine = ""
    }

    private func runtimeLogLevel(for line: String) -> LogLevel {
        if let range = line.range(of: "level=") {
            let value = line[range.upperBound...]
                .prefix { !$0.isWhitespace }
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                .uppercased()
            switch value {
            case "WARN", "WARNING": return .warning
            case "ERROR", "FATAL": return .error
            case "INFO", "DEBUG", "TRACE": return .info
            default: break
            }
        }
        let lower = line.lowercased()
        return lower.contains("error") || lower.contains("failed") ? .error : (lower.contains("warn") ? .warning : .info)
    }

    private func appendLog(_ level: LogLevel, stage: String, _ text: String) {
        logs.append(LogEntry(level: level, stage: stage, text: sanitize(text)))
        if logs.count > 1_000 { logs.removeFirst(logs.count - 1_000) }
    }

    private func sanitize(_ line: String) -> String {
        let withoutQuery = line.replacingOccurrences(of: #"https?://[^\s?]+\?[^\s]+"#, with: "[URL query removed]", options: .regularExpression)
        return withoutQuery.replacingOccurrences(of: #"(?i)(authorization|cookie|token|api[_-]?key)\s*[:=]\s*\S+"#, with: "$1=[redacted]", options: .regularExpression)
    }

    private func isManagementPortOccupied() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(38_471).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private let supervisorScript = """
    runtime="$1"
    config="$2"
    app_pid="$3"
    log() {
      printf '%s [tunnel-supervisor pid=%s] %s\\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$$" "$*" >&2
    }
    stdin_watcher=""
    parent_watcher=""
    log "supervisor started; monitoring App pid=$app_pid"
    exec 3<&0
    log "supervisor duplicated App stdin to fd=3 for stdin_watcher"
    "$runtime" run --config "$config" &
    runtime_pid=$!
    log "runtime started pid=$runtime_pid"
    stop_watchers() {
      if [ -n "$stdin_watcher" ]; then
        kill "$stdin_watcher" 2>/dev/null || true
        wait "$stdin_watcher" 2>/dev/null || true
      fi
      if [ -n "$parent_watcher" ]; then
        kill "$parent_watcher" 2>/dev/null || true
        wait "$parent_watcher" 2>/dev/null || true
      fi
    }
    cleanup() {
      log "cleanup sending SIGTERM to runtime pid=$runtime_pid"
      if kill -TERM "$runtime_pid" 2>/dev/null; then
        log "cleanup SIGTERM sent to runtime pid=$runtime_pid"
      else
        log "cleanup SIGTERM was not delivered to runtime pid=$runtime_pid"
      fi
      wait "$runtime_pid" 2>/dev/null
      log "cleanup runtime wait returned status=$?"
      stop_watchers
    }
    handle_signal() {
      log "supervisor received signal=$1"
      cleanup
      log "supervisor exiting reason=received_$1"
      exit 0
    }
    trap 'handle_signal TERM' TERM
    trap 'handle_signal INT' INT
    trap 'handle_signal HUP' HUP
    (
      log "stdin_watcher started; waiting for stdin read on fd=3"
      IFS= read -r _ <&3
      read_status=$?
      log "stdin_watcher read returned status=$read_status"
      log "stdin_watcher sending SIGTERM to runtime pid=$runtime_pid"
      if kill -TERM "$runtime_pid" 2>/dev/null; then
        log "stdin_watcher SIGTERM sent to runtime pid=$runtime_pid"
      else
        log "stdin_watcher SIGTERM was not delivered to runtime pid=$runtime_pid"
      fi
      log "stdin_watcher exiting reason=read_returned"
    ) &
    stdin_watcher=$!
    log "stdin_watcher started pid=$stdin_watcher"
    (
      log "parent_watcher started; monitoring App pid=$app_pid"
      while kill -0 "$app_pid" 2>/dev/null; do
        sleep 1
      done
      if kill -0 "$runtime_pid" 2>/dev/null; then
        # Signal before logging: after an abnormal App exit the log pipe may be gone.
        kill -TERM "$runtime_pid" 2>/dev/null || true
        log "parent_watcher detected App pid=$app_pid exited; SIGTERM sent to runtime pid=$runtime_pid"
      else
        log "parent_watcher detected App pid=$app_pid exited; runtime was already stopped"
      fi
      log "parent_watcher exiting reason=app_process_exited"
    ) &
    parent_watcher=$!
    log "parent_watcher started pid=$parent_watcher"
    wait "$runtime_pid"
    runtime_status=$?
    log "runtime wait returned status=$runtime_status"
    stop_watchers
    log "supervisor exiting reason=runtime_wait status=$runtime_status"
    exit "$runtime_status"
    """

    private enum RuntimeError: LocalizedError {
        case missingRuntime, applicationSupportUnavailable, invalidConfiguration
        var errorDescription: String? {
            switch self {
            case .missingRuntime: "Bundled tunnel-client runtime was not found."
            case .applicationSupportUnavailable: "Secure Tunnel runtime configuration directory is unavailable."
            case .invalidConfiguration: "Secure Tunnel configuration could not be generated."
            }
        }
    }
}
