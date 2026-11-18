import SwiftUI

struct MCPServerView: View {
    private enum LogViewMode: String, CaseIterable, Identifiable {
        case requests = "请求记录"
        case rawLogs = "原始日志"

        var id: Self { self }
    }

    private enum RequestOutcome {
        case succeeded(MCPServerManager.LogEntry)
        case failed(MCPServerManager.LogEntry)
        case timedOut(MCPServerManager.LogEntry)
        case unconfirmed

        var label: String {
            switch self {
            case .succeeded: "成功"
            case .failed: "失败"
            case .timedOut: "超时"
            case .unconfirmed: "状态未确认"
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
        let entries: [MCPServerManager.LogEntry]
        let outcome: RequestOutcome

        var id: String { requestID }
        var startedAt: Date { entries.first?.timestamp ?? .distantPast }
        var completedAt: Date? { outcome.terminalEntry?.timestamp }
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
            return RequestRecord(requestID: requestID, entries: requestEntries, outcome: requestOutcome(for: requestEntries))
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
                    fact("监听地址", manager.address, selectable: true)
                    fact("PID", manager.processID.map(String.init) ?? "—")
                    fact("启动时间", manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—")
                }
                VStack(alignment: .leading, spacing: 8) {
                    fact("监听地址", manager.address, selectable: true)
                    HStack(spacing: 0) {
                        fact("PID", manager.processID.map(String.init) ?? "—")
                        fact("启动时间", manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—")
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
            Text("MCP Server").font(.title2.weight(.semibold))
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
            Button("启动", action: manager.start).disabled(!canStart)
            Button("停止", action: manager.stop).disabled(!canStop)
            Button("重启", action: manager.restart).disabled(!canRestart)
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
                Text("端口已由外部进程占用。JobPipeline 无法管理该进程，也无法读取它的日志。").font(.callout)
                Spacer(minLength: 8)
                Button("复制诊断命令", action: copyPortDiagnostic).controlSize(.small)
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
            Text("运行记录").font(.headline)
            Picker("日志视图", selection: $logViewMode) {
                ForEach(LogViewMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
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
            Button("清空显示", role: .destructive, action: manager.clearDisplayedLogs)
                .disabled(manager.logs.isEmpty)
        case .rawLogs:
            HStack(spacing: 8) {
                logFilterMenu
                Toggle("自动滚动", isOn: $autoScroll).toggleStyle(.checkbox)
                Button("复制全部", action: copyAll).disabled(entries.isEmpty)
                Button("清空显示", role: .destructive, action: manager.clearDisplayedLogs).disabled(manager.logs.isEmpty)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder private var compactToolbarActions: some View {
        switch logViewMode {
        case .requests:
            Button("清空显示", role: .destructive, action: manager.clearDisplayedLogs)
                .disabled(manager.logs.isEmpty)
        case .rawLogs:
            Menu {
                Picker("日志级别", selection: $filter) {
                    Text("全部").tag(MCPServerManager.LogLevel?.none)
                    Text("信息").tag(Optional(MCPServerManager.LogLevel.info))
                    Text("警告").tag(Optional(MCPServerManager.LogLevel.warning))
                    Text("错误").tag(Optional(MCPServerManager.LogLevel.error))
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("自动滚动", isOn: $autoScroll)
                Button("复制全部", action: copyAll).disabled(entries.isEmpty)
                Button("清空显示", role: .destructive, action: manager.clearDisplayedLogs).disabled(manager.logs.isEmpty)
            } label: {
                Label("日志选项", systemImage: "slider.horizontal.3")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var logFilterMenu: some View {
        Picker("日志级别", selection: $filter) {
            Text("全部").tag(MCPServerManager.LogLevel?.none)
            Text("信息").tag(Optional(MCPServerManager.LogLevel.info))
            Text("警告").tag(Optional(MCPServerManager.LogLevel.warning))
            Text("错误").tag(Optional(MCPServerManager.LogLevel.error))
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
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(.secondary)
                Text("extract_boss_job").font(.callout.weight(.semibold))
                requestOutcomeBadge(record.outcome)
                Spacer(minLength: 8)
                Text(record.startedAt.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(requestDuration(for: record))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 45, alignment: .trailing)
                Button(expandedRequestIDs.contains(record.requestID) ? "收起" : "详情") {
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
                        Text("Request ID: \(record.requestID)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Spacer()
                        Button("复制诊断") { copyRequestDiagnostics(record) }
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
                Text(logSource(for: entry)).foregroundStyle(.secondary).frame(width: 92, alignment: .leading).lineLimit(1)
                Text(logSummary(for: entry)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Button(expandedLogEntries.contains(entry.id) ? "收起" : "详情") {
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

    private var emptyTitle: String { switch manager.status { case .stopped: "服务尚未启动"; case .portOccupied: "无法读取外部服务日志"; case .running: "等待 MCP Server 日志输出"; case .error: "MCP Server 出现错误"; case .starting: "正在启动 MCP Server"; case .stopping: "正在停止 MCP Server" } }
    private var emptyDescription: String { switch manager.status { case .stopped: "启动服务后，JobPipeline 启动的 MCP Server 输出将显示在这里。"; case .portOccupied: "127.0.0.1:3333 正由其他进程使用；JobPipeline 不会读取该进程的 stdout 或 stderr。"; case .running: "服务已就绪。调用 /health 或 MCP 工具后，新日志会实时显示。"; case let .error(message): message; case .starting: "正在等待本地服务通过健康检查。"; case .stopping: "正在结束由 JobPipeline 启动的 MCP Server。" } }
    private var emptySymbol: String { switch manager.status { case .portOccupied, .error: "exclamationmark.triangle"; case .running: "text.line.first.and.arrowtriangle.forward"; case .stopped: "power"; case .starting, .stopping: "arrow.triangle.2.circlepath" } }
    private var requestEmptyTitle: String {
        if case .running = manager.status { return "服务已就绪" }
        return "尚无 MCP 工具请求"
    }
    private var requestEmptyDescription: String {
        if case .running = manager.status { return "MCP Server 正在运行，等待工具请求。Safari Probe 仅保留在原始日志中。" }
        return "调用 extract_boss_job 后，请求摘要会显示在这里。Safari Probe 仅保留在原始日志中。"
    }
    private var requestEmptySymbol: String {
        if case .running = manager.status { return "checkmark.circle" }
        return "clock.arrow.circlepath"
    }
    private var canStart: Bool { switch manager.status { case .stopped, .error, .portOccupied: true; default: false } }
    private var canStop: Bool { manager.processID != nil }
    private var canRestart: Bool { manager.processID != nil }
    private var statusText: String { switch manager.status { case .stopped: "Stopped"; case .starting: "Starting"; case .running: "Running"; case .stopping: "Stopping"; case .portOccupied: "Port Occupied"; case .error: "Error" } }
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
    private func logSummary(for entry: MCPServerManager.LogEntry) -> String {
        guard entry.text.hasPrefix("[lifecycle "), let range = entry.text.range(of: "] ") else {
            return entry.text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let event = String(entry.text[range.upperBound...])
        switch event {
        case "start entered", "start task.run succeeded": return "MCP Server starting"
        case "restart entered", "restart marked pending; requesting stop": return "Restart requested"
        case "stop entered", "stop requesting stdin writer close", "stop request completed": return "Stopping MCP Server"
        case "terminationHandler main-thread cleanup completed": return "Previous process terminated"
        case "terminationHandler calling start for pending restart": return "Starting new MCP Server"
        default: return event
        }
    }

    private func requestOutcome(for entries: [MCPServerManager.LogEntry]) -> RequestOutcome {
        if let entry = entries.last(where: { $0.text.contains("result_received success") }) {
            return .succeeded(entry)
        }
        if let entry = entries.last(where: { $0.text.contains("result_received failure") }) {
            return .failed(entry)
        }
        if let entry = entries.last(where: { $0.text.contains("native_dispatch_failed") }) {
            return .failed(entry)
        }
        if let entry = entries.last(where: { $0.text.hasSuffix(" timeout") || $0.text.contains("] timeout") }) {
            return .timedOut(entry)
        }
        return .unconfirmed
    }

    private func requestSummary(for record: RequestRecord) -> String {
        switch record.outcome {
        case .succeeded:
            return "Safari 已返回岗位提取结果。"
        case let .failed(entry):
            return requestStageText(entry, requestID: record.requestID)
        case let .timedOut(entry):
            return requestStageText(entry, requestID: record.requestID)
        case .unconfirmed:
            return record.entries.last.map { requestStageText($0, requestID: record.requestID) } ?? "尚未收到可确认的完成状态。"
        }
    }

    private func requestStageText(_ entry: MCPServerManager.LogEntry, requestID: String) -> String {
        let prefix = "[extract:\(requestID)]"
        let text = entry.text.hasPrefix(prefix) ? String(entry.text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) : entry.text
        return text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func requestDuration(for record: RequestRecord) -> String {
        guard let completedAt = record.completedAt else { return "—" }
        return String(format: "%.1fs", max(0, completedAt.timeIntervalSince(record.startedAt)))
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
