import SwiftUI

struct MCPServerView: View {
    private enum LogViewMode: String, CaseIterable, Identifiable {
        case requests = "请求记录"
        case rawLogs = "原始日志"

        var id: Self { self }
        var title: LocalizedStringKey { self == .requests ? "mcp.logs.requests" : "mcp.logs.raw" }
    }

    private enum RequestOutcome {
        case succeeded(MCPServerManager.LogEntry)
        case failed(MCPServerManager.LogEntry)
        case timedOut(MCPServerManager.LogEntry)
        case unconfirmed

        var label: String {
            switch self {
            case .succeeded: String(localized: "mcp.request.succeeded")
            case .failed: String(localized: "mcp.request.failed")
            case .timedOut: String(localized: "mcp.request.timedOut")
            case .unconfirmed: String(localized: "mcp.request.unconfirmed")
            }
        }

        var color: Color {
            switch self {
            case .succeeded: .green
            case .failed: .red
            case .timedOut: .orange
            case .unconfirmed: .secondary
            }
        }

        var terminalEntry: MCPServerManager.LogEntry? {
            switch self {
            case let .succeeded(entry), let .failed(entry), let .timedOut(entry): entry
            case .unconfirmed: nil
            }
        }
    }

    private struct RequestRecord: Identifiable {
        let requestID: String
        let tool: String
        let entries: [MCPServerManager.LogEntry]
        let outcome: RequestOutcome

        var id: String { requestID }
        var startedAt: Date { entries.first?.timestamp ?? .distantPast }
        var completedAt: Date? { outcome.terminalEntry?.timestamp }
        var durationMs: Int? {
            outcome.terminalEntry?.durationMs ?? entries.compactMap(\.durationMs).last
        }
    }

    @ObservedObject var manager: MCPServerManager
    @State private var logViewMode: LogViewMode = .requests
    @State private var filter: MCPServerManager.LogLevel?
    @State private var autoScroll = true
    @State private var expandedLogEntries: Set<UUID> = []
    @State private var expandedRequestIDs: Set<String> = []

    private var entries: [MCPServerManager.LogEntry] {
        guard let filter else { return manager.logs }
        return manager.logs.filter { $0.level == filter }
    }

    private var requestRecords: [RequestRecord] {
        let grouped = Dictionary(grouping: manager.logs.compactMap { entry in
            entry.requestID.map { ($0, entry) }
        }, by: { $0.0 })

        return grouped.compactMap { requestID, pairs in
            let requestEntries = pairs.map(\.1).sorted { $0.timestamp < $1.timestamp }
            guard !requestEntries.isEmpty else { return nil }
            let tool = requestEntries.compactMap(\.tool).first ?? "mcp_request"
            return RequestRecord(
                requestID: requestID,
                tool: tool,
                entries: requestEntries,
                outcome: requestOutcome(for: requestEntries)
            )
        }
        .sorted { $0.startedAt > $1.startedAt }
    }

    var body: some View {
        VStack(spacing: 0) {
            serverControl
            Divider()
            logsWorkspace
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var serverControl: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) { heading; Spacer(minLength: 16); serverActions }
                VStack(alignment: .leading, spacing: 12) { heading; serverActions }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    fact(String(localized: "mcp.address"), manager.address, selectable: true)
                    fact("PID", manager.processID.map(String.init) ?? "—")
                    fact(String(localized: "service.startedAt"), manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—")
                }
                VStack(alignment: .leading, spacing: 8) {
                    fact(String(localized: "mcp.address"), manager.address, selectable: true)
                    HStack(spacing: 0) {
                        fact("PID", manager.processID.map(String.init) ?? "—")
                        fact(String(localized: "service.startedAt"), manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—")
                    }
                }
            }
            detailMessage
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .background(.bar)
    }

    private var heading: some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack").foregroundStyle(.secondary)
            Text("page.mcpServer").font(.title2.weight(.semibold))
            statusBadge
        }
    }

    private var statusBadge: some View {
        Label(statusText, systemImage: statusSymbol)
            .font(.subheadline.weight(.medium)).foregroundStyle(statusColor)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(statusColor.opacity(0.13), in: Capsule())
    }

    private var serverActions: some View {
        HStack(spacing: 8) {
            Button("action.start", action: manager.start).disabled(!canStart)
            Button("action.stop", action: manager.stop).disabled(!canStop)
            Button("action.restart", action: manager.restart).disabled(!canRestart)
        }.controlSize(.regular).fixedSize(horizontal: true, vertical: false)
    }

    private func fact(_ label: String, _ value: String, selectable: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            if selectable { Text(value).font(.callout.monospacedDigit()).lineLimit(1).textSelection(.enabled) }
            else { Text(value).font(.callout.monospacedDigit()).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 18)
    }

    @ViewBuilder private var detailMessage: some View {
        if case .portOccupied = manager.status {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("mcp.port.occupiedHelp").font(.callout)
                Spacer(minLength: 8)
                Button("action.copyDiagnosticCommand", action: copyPortDiagnostic).controlSize(.small)
            }.padding(10).background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        } else if showsStatusDiagnostic, !diagnosticText.isEmpty {
            Text(diagnosticText).font(.callout).foregroundStyle(statusIsError ? .red : .secondary)
                .textSelection(.enabled).lineLimit(3)
        }
    }

    private var logsWorkspace: some View {
        VStack(spacing: 0) {
            workspaceToolbar
            Divider()
            if logViewMode == .requests {
                requestWorkspace
            } else {
                rawLogsWorkspace
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var rawLogsWorkspace: some View { logContent }
    private var requestWorkspace: some View { requestContent }

    private var workspaceToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                toolbarLeading
                Spacer(minLength: 8)
                toolbarActions
            }
            HStack(spacing: 12) {
                toolbarLeading
                Spacer(minLength: 8)
                compactToolbarActions
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
    }

    private var toolbarLeading: some View {
        HStack(spacing: 12) {
            Text("mcp.logs.activity")
                .font(.headline)
                .fixedSize(horizontal: true, vertical: false)
            Picker("mcp.logs.mode", selection: $logViewMode) {
                ForEach(LogViewMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var toolbarActions: some View {
        switch logViewMode {
        case .requests:
            Button("action.clearDisplay", role: .destructive, action: manager.clearDisplayedLogs)
                .disabled(manager.logs.isEmpty)
        case .rawLogs:
            HStack(spacing: 8) {
                logFilterMenu
                Toggle("logs.autoScroll", isOn: $autoScroll).toggleStyle(.checkbox)
                Button("action.copyAll", action: copyAll).disabled(entries.isEmpty)
                Button("action.clearDisplay", role: .destructive, action: manager.clearDisplayedLogs).disabled(manager.logs.isEmpty)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder private var compactToolbarActions: some View {
        switch logViewMode {
        case .requests:
            Button("action.clearDisplay", role: .destructive, action: manager.clearDisplayedLogs)
                .disabled(manager.logs.isEmpty)
        case .rawLogs:
            Menu {
                Picker("logs.level", selection: $filter) {
                    Text("filter.all").tag(MCPServerManager.LogLevel?.none)
                    Text("logs.level.info").tag(Optional(MCPServerManager.LogLevel.info))
                    Text("logs.level.warning").tag(Optional(MCPServerManager.LogLevel.warning))
                    Text("logs.level.error").tag(Optional(MCPServerManager.LogLevel.error))
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("logs.autoScroll", isOn: $autoScroll)
                Button("action.copyAll", action: copyAll).disabled(entries.isEmpty)
                Button("action.clearDisplay", role: .destructive, action: manager.clearDisplayedLogs).disabled(manager.logs.isEmpty)
            } label: {
                Label("mcp.logs.options", systemImage: "slider.horizontal.3")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var logFilterMenu: some View {
        Picker("logs.level", selection: $filter) {
            Text("filter.all").tag(MCPServerManager.LogLevel?.none)
            Text("logs.level.info").tag(Optional(MCPServerManager.LogLevel.info))
            Text("logs.level.warning").tag(Optional(MCPServerManager.LogLevel.warning))
            Text("logs.level.error").tag(Optional(MCPServerManager.LogLevel.error))
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(minWidth: 76)
    }

    @ViewBuilder private var logContent: some View {
        if entries.isEmpty {
            ContentUnavailableView(emptyTitle, systemImage: emptySymbol, description: Text(emptyDescription))
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(entries) { entry in logRow(entry).id(entry.id) }
                    }.padding(16)
                }.textSelection(.enabled)
                    .onChange(of: entries.last?.id) { _, id in
                        guard autoScroll, let id else { return }
                        withAnimation(.linear(duration: 0.12)) { proxy.scrollTo(id, anchor: .bottom) }
                    }
            }.background(.quaternary.opacity(0.32))
        }
    }

    @ViewBuilder private var requestContent: some View {
        if requestRecords.isEmpty {
            ContentUnavailableView(
                requestEmptyTitle,
                systemImage: requestEmptySymbol,
                description: Text(requestEmptyDescription)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(requestRecords) { record in
                        requestRow(record)
                    }
                }
                .padding(16)
            }
            .background(.quaternary.opacity(0.32))
        }
    }

    private func requestRow(_ record: RequestRecord) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: toolIcon(for: record.tool))
                    .foregroundStyle(.secondary)
                Text(record.tool).font(.callout.weight(.semibold))
                requestOutcomeBadge(record.outcome)
                Spacer(minLength: 8)
                Text(record.startedAt.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(requestDuration(for: record))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 45, alignment: .trailing)
                Button(expandedRequestIDs.contains(record.requestID) ? String(localized: "action.collapse") : String(localized: "action.details")) {
                    toggleRequestDetails(record.requestID)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }

            Text(requestSummary(for: record))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            if expandedRequestIDs.contains(record.requestID) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(localized: "mcp.request.id", defaultValue: "Request ID: \(record.requestID)"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Spacer()
                        Button("action.copyDiagnostics") { copyRequestDiagnostics(record) }
                            .controlSize(.mini)
                    }
                    ForEach(record.entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                .foregroundStyle(.secondary)
                                .frame(width: 74, alignment: .leading)
                            Text(entry.level.rawValue.uppercased())
                                .foregroundStyle(color(entry.level))
                                .frame(width: 54, alignment: .leading)
                            Text(requestStageText(entry, requestID: record.requestID))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(.caption, design: .monospaced))
                    }
                }
                .padding(9)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.45)))
    }

    private func requestOutcomeBadge(_ outcome: RequestOutcome) -> some View {
        Text(outcome.label)
            .font(.caption.weight(.medium))
            .foregroundStyle(outcome.color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(outcome.color.opacity(0.13), in: Capsule())
    }

    private func logRow(_ entry: MCPServerManager.LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(entry.timestamp.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
                Text(entry.level.rawValue.uppercased()).foregroundStyle(color(entry.level)).frame(width: 54, alignment: .leading)
                Text(logSourceLabel(for: entry)).foregroundStyle(.secondary).frame(width: 92, alignment: .leading).lineLimit(1)
                Text(logSummary(for: entry)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Button(expandedLogEntries.contains(entry.id) ? String(localized: "action.collapse") : String(localized: "action.details")) {
                    toggleLogDetails(entry.id)
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
            }
            if expandedLogEntries.contains(entry.id) {
                Text(entry.text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .font(.system(.caption, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyTitle: String { switch manager.status { case .stopped: String(localized: "mcp.empty.stopped"); case .portOccupied: String(localized: "mcp.empty.external"); case .running: String(localized: "mcp.empty.waiting"); case .error: String(localized: "mcp.empty.error"); case .starting: String(localized: "mcp.empty.starting"); case .stopping: String(localized: "mcp.empty.stopping") } }
    private var emptyDescription: String { switch manager.status { case .stopped: String(localized: "mcp.empty.stoppedHelp"); case .portOccupied: String(localized: "mcp.empty.externalHelp"); case .running: String(localized: "mcp.empty.waitingHelp"); case let .error(message): message; case .starting: String(localized: "mcp.empty.startingHelp"); case .stopping: String(localized: "mcp.empty.stoppingHelp") } }
    private var emptySymbol: String { switch manager.status { case .portOccupied, .error: "exclamationmark.triangle"; case .running: "text.line.first.and.arrowtriangle.forward"; case .stopped: "power"; case .starting, .stopping: "arrow.triangle.2.circlepath" } }
    private var requestEmptyTitle: String {
        if case .running = manager.status { return String(localized: "mcp.request.ready") }
        return String(localized: "mcp.request.empty")
    }
    private var requestEmptyDescription: String {
        if case .running = manager.status { return String(localized: "mcp.request.readyHelp") }
        return String(localized: "mcp.request.emptyHelp")
    }
    private var requestEmptySymbol: String {
        if case .running = manager.status { return "checkmark.circle" }
        return "clock.arrow.circlepath"
    }
    private var canStart: Bool { switch manager.status { case .stopped, .error, .portOccupied: true; default: false } }
    private var canStop: Bool { manager.processID != nil }
    private var canRestart: Bool { manager.processID != nil }
    private var statusText: String { switch manager.status { case .stopped: String(localized: "service.status.stopped"); case .starting: String(localized: "service.status.starting"); case .running: String(localized: "service.status.running"); case .stopping: String(localized: "service.status.stopping"); case .portOccupied: String(localized: "service.status.portOccupied"); case .error: String(localized: "service.status.error") } }
    private var statusSymbol: String { switch manager.status { case .running: "checkmark.circle.fill"; case .portOccupied, .error: "exclamationmark.triangle.fill"; case .starting, .stopping: "arrow.triangle.2.circlepath"; case .stopped: "stop.circle" } }
    private var statusColor: Color { switch manager.status { case .running: .green; case .portOccupied: .orange; case .error: .red; case .stopped, .starting, .stopping: .secondary } }
    private var statusIsError: Bool { if case .error = manager.status { return true }; return false }
    private var showsStatusDiagnostic: Bool { if case .error = manager.status { return true }; return false }
    private var diagnosticText: String { if case let .error(message) = manager.status { return message }; return "" }
    private func color(_ level: MCPServerManager.LogLevel) -> Color { switch level { case .info: .secondary; case .warning: .orange; case .error: .red } }
    private func logSource(for entry: MCPServerManager.LogEntry) -> String {
        if entry.requestID != nil { return "Request" }
        if entry.text.hasPrefix("[lifecycle ") { return "Lifecycle" }
        return "Server"
    }
    private func logSourceLabel(for entry: MCPServerManager.LogEntry) -> String {
        switch logSource(for: entry) {
        case "Request": String(localized: "mcp.log.source.request")
        case "Lifecycle": String(localized: "mcp.log.source.lifecycle")
        default: String(localized: "mcp.log.source.server")
        }
    }
    private func logSummary(for entry: MCPServerManager.LogEntry) -> String {
        guard entry.text.hasPrefix("[lifecycle "), let range = entry.text.range(of: "] ") else {
            return entry.text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let event = String(entry.text[range.upperBound...])
        switch event {
        case "start entered", "start task.run succeeded": return String(localized: "mcp.log.starting")
        case "restart entered", "restart marked pending; requesting stop": return String(localized: "mcp.log.restart")
        case "stop entered", "stop requesting stdin writer close", "stop request completed": return String(localized: "mcp.empty.stopping")
        case "terminationHandler main-thread cleanup completed": return String(localized: "mcp.log.terminated")
        case "terminationHandler calling start for pending restart": return String(localized: "mcp.log.startingNew")
        default: return event
        }
    }

    private func toolIcon(for tool: String) -> String {
        switch tool {
        case "extract_boss_job":
            return "safari"
        case "list_inbox_items", "get_inbox_item", "delete_inbox_items", "convert_inbox_to_application":
            return "tray"
        case "create_application", "update_application", "get_application", "search_applications":
            return "briefcase"
        case "capture_current_iphone_frame", "capture_current_iphone_page", "start_iphone_page_capture", "get_iphone_capture_result":
            return "iphone"
        case "ping_jobpipeline":
            return "network"
        case "get_jobpipeline_schema":
            return "curlybraces"
        default:
            return "wrench.and.screwdriver"
        }
    }

    private func toolSuccessSummary(for tool: String) -> String {
        switch tool {
        case "extract_boss_job":
            return String(localized: "mcp.summary.extract")
        case "list_inbox_items":
            return String(localized: "mcp.summary.listInbox")
        case "get_inbox_item":
            return String(localized: "mcp.summary.readInbox")
        case "delete_inbox_items":
            return String(localized: "mcp.summary.deleteInbox")
        case "convert_inbox_to_application":
            return String(localized: "mcp.summary.convertInbox")
        case "create_application":
            return String(localized: "mcp.summary.createApplication")
        case "update_application":
            return String(localized: "mcp.summary.updateApplication")
        case "get_application":
            return String(localized: "mcp.summary.getApplication")
        case "search_applications":
            return String(localized: "mcp.summary.searchApplications")
        case "capture_current_iphone_frame":
            return String(localized: "mcp.summary.captureFrame")
        case "capture_current_iphone_page":
            return String(localized: "mcp.summary.capturePage")
        case "start_iphone_page_capture":
            return String(localized: "mcp.summary.beginCapture")
        case "get_iphone_capture_result":
            return String(localized: "mcp.summary.captureResult")
        case "ping_jobpipeline":
            return String(localized: "mcp.summary.pong")
        case "get_jobpipeline_schema":
            return String(localized: "mcp.summary.schema")
        default:
            return String(localized: "mcp.summary.success")
        }
    }

    private func requestOutcome(for entries: [MCPServerManager.LogEntry]) -> RequestOutcome {
        for entry in entries.reversed() {
            if entry.status == .timeout || entry.text.hasSuffix(" timeout") || entry.text.contains("] timeout") {
                return .timedOut(entry)
            }
            if entry.status == .failure || entry.text.contains("result_received failure") || entry.text.contains("native_dispatch_failed") {
                return .failed(entry)
            }
            if entry.status == .success || entry.text.contains("result_received success") {
                return .succeeded(entry)
            }
        }
        return .unconfirmed
    }

    private func requestSummary(for record: RequestRecord) -> String {
        switch record.outcome {
        case .succeeded:
            return toolSuccessSummary(for: record.tool)
        case let .failed(entry):
            return requestStageText(entry, requestID: record.requestID)
        case let .timedOut(entry):
            return requestStageText(entry, requestID: record.requestID)
        case .unconfirmed:
            return record.entries.last.map { requestStageText($0, requestID: record.requestID) } ?? String(localized: "mcp.summary.unconfirmed")
        }
    }

    private func requestStageText(_ entry: MCPServerManager.LogEntry, requestID: String) -> String {
        var text = entry.text
        if text.hasPrefix("["), let closingIndex = text.firstIndex(of: "]") {
            let nextIndex = text.index(after: closingIndex)
            text = String(text[nextIndex...]).trimmingCharacters(in: .whitespaces)
        }
        return text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func requestDuration(for record: RequestRecord) -> String {
        if let durationMs = record.durationMs {
            if durationMs < 1000 {
                return Duration.milliseconds(durationMs).formatted(.units(allowed: [.milliseconds], width: .abbreviated))
            } else {
                return Duration.milliseconds(durationMs).formatted(.units(allowed: [.seconds], width: .abbreviated, fractionalPart: .show(length: 1)))
            }
        }
        guard let completedAt = record.completedAt else { return "—" }
        return Duration.seconds(max(0, completedAt.timeIntervalSince(record.startedAt))).formatted(.units(allowed: [.seconds], width: .abbreviated, fractionalPart: .show(length: 1)))
    }

    private func toggleLogDetails(_ id: UUID) {
        if expandedLogEntries.contains(id) { expandedLogEntries.remove(id) }
        else { expandedLogEntries.insert(id) }
    }
    private func toggleRequestDetails(_ requestID: String) {
        if expandedRequestIDs.contains(requestID) { expandedRequestIDs.remove(requestID) }
        else { expandedRequestIDs.insert(requestID) }
    }
    private func copyAll() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entries.map { "\($0.timestamp.formatted(date: .omitted, time: .standard)) [\($0.level.rawValue)] [\(logSource(for: $0))] \($0.text)" }.joined(separator: "\n"), forType: .string) }
    private func copyRequestDiagnostics(_ record: RequestRecord) {
        let text = record.entries.map { entry in
            "\(entry.timestamp.formatted(date: .omitted, time: .standard)) [\(entry.level.rawValue)] \(entry.text)"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private func copyPortDiagnostic() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("lsof -nP -iTCP:3333 -sTCP:LISTEN", forType: .string) }
}
