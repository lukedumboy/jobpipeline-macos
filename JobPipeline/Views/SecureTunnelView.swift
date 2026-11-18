import SwiftUI

struct SecureTunnelView: View {
    @ObservedObject var configuration: TunnelConfigurationStore
    @ObservedObject var manager: TunnelManager
    @State private var tunnelIDDraft = ""
    @State private var runtimeAPIKeyDraft = ""
    @State private var configurationError: String?
    @State private var showDeleteConfirmation = false
    @State private var filter: TunnelManager.LogLevel?
    @State private var autoScroll = true
    @State private var configurationExpanded = true
    @State private var expandedLogEntries: Set<UUID> = []

    private var entries: [TunnelManager.LogEntry] {
        guard let filter else { return manager.logs }
        return manager.logs.filter { $0.level == filter }
    }

    var body: some View {
        VStack(spacing: 0) {
            connectionControl
            Divider()
            configurationSection
            Divider()
            logsWorkspace
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if tunnelIDDraft.isEmpty { tunnelIDDraft = configuration.tunnelID }
            configurationExpanded = !configuration.isConfigured
        }
        .alert("Tunnel 配置无法保存", isPresented: Binding(get: { configurationError != nil }, set: { if !$0 { configurationError = nil } })) {
            Button("好", role: .cancel) { configurationError = nil }
        } message: { Text(configurationError ?? "未知错误") }
        .confirmationDialog("删除本地 Tunnel 凭证？", isPresented: $showDeleteConfirmation) {
            Button("删除本地凭证", role: .destructive, action: deleteConfiguration)
            Button("取消", role: .cancel) {}
        } message: { Text("这会停止当前 Tunnel，并删除本机保存的 Tunnel ID 和 Runtime API Key。") }
    }

    private var connectionControl: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) { heading; Spacer(minLength: 16); connectionActions }
                VStack(alignment: .leading, spacing: 12) { heading; connectionActions }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    fact("Tunnel ID", maskedTunnelID, selectable: true)
                    fact("Runtime", "v\(manager.runtimeVersion)")
                    fact("管理端口", manager.managementAddress, selectable: true)
                    fact("PID", manager.processID.map(String.init) ?? "—")
                    fact("启动时间", manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—")
                    fact("最近连接", manager.lastConnectedAt?.formatted(date: .abbreviated, time: .standard) ?? "—")
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 0) { fact("Tunnel ID", maskedTunnelID, selectable: true); fact("Runtime", "v\(manager.runtimeVersion)") }
                    HStack(spacing: 0) { fact("管理端口", manager.managementAddress, selectable: true); fact("PID", manager.processID.map(String.init) ?? "—") }
                    HStack(spacing: 0) { fact("启动时间", manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—"); fact("最近连接", manager.lastConnectedAt?.formatted(date: .abbreviated, time: .standard) ?? "—") }
                }
            }
            diagnostics
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .background(.bar)
    }

    private var heading: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield").foregroundStyle(.secondary)
            Text("Secure Tunnel").font(.title2.weight(.semibold))
            statusBadge
        }
    }

    private var statusBadge: some View {
        Label(statusText, systemImage: statusSymbol)
            .font(.subheadline.weight(.medium)).foregroundStyle(statusColor)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(statusColor.opacity(0.13), in: Capsule())
    }

    private var connectionActions: some View {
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
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 18)
    }

    @ViewBuilder private var diagnostics: some View {
        if case .managementPortOccupied = manager.status {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(manager.detail).font(.callout)
                Spacer(minLength: 8)
                Button("复制诊断命令", action: copyPortDiagnostic).controlSize(.small)
            }.padding(10).background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        } else if showsStatusDiagnostic, !diagnosticText.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                if let stage = manager.lastFailureStage { Text(stage).font(.caption.weight(.semibold)).foregroundStyle(.red) }
                Text(diagnosticText).font(.callout).foregroundStyle(isError ? .red : .secondary).textSelection(.enabled)
            }
        }
    }

    private var configurationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("Configuration", systemImage: "key") .font(.headline)
                Text(configuration.isConfigured ? "Configured" : "Not Configured")
                    .font(.caption.weight(.medium)).foregroundStyle(configuration.isConfigured ? Color.green : Color.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background((configuration.isConfigured ? Color.green : Color.secondary).opacity(0.13), in: Capsule())
                Spacer()
                Button {
                    configurationExpanded.toggle()
                } label: {
                    Label(configurationExpanded ? "收起" : "展开", systemImage: configurationExpanded ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                Link("配置帮助", destination: URL(string: "https://developers.openai.com/api/docs/guides/secure-mcp-tunnels")!).font(.callout)
            }
            if configurationExpanded {
                Text("Tunnel ID 保存在本机应用支持目录；Runtime API Key 仅保存在 macOS Keychain，且不会在界面中显示。")
                    .font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        TextField("Tunnel ID", text: $tunnelIDDraft).textFieldStyle(.roundedBorder).frame(minWidth: 230, maxWidth: 420)
                        SecureField("Runtime API Key", text: $runtimeAPIKeyDraft).textFieldStyle(.roundedBorder).frame(minWidth: 230, maxWidth: 420)
                    }
                    VStack(spacing: 8) {
                        TextField("Tunnel ID", text: $tunnelIDDraft).textFieldStyle(.roundedBorder)
                        SecureField("Runtime API Key", text: $runtimeAPIKeyDraft).textFieldStyle(.roundedBorder)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { configurationActions; Spacer(minLength: 8); configurationHint }
                    VStack(alignment: .leading, spacing: 8) { configurationActions; configurationHint }
                }
            }
        }.padding(.horizontal, 20).padding(.vertical, 13)
    }

    private var configurationActions: some View {
        HStack(spacing: 8) {
            Button("保存配置", action: saveConfiguration)
            Button("更新密钥", action: updateRuntimeAPIKey).disabled(runtimeAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("删除本地凭证", role: .destructive) { showDeleteConfirmation = true }
                .disabled(configuration.tunnelID.isEmpty && !configuration.hasRuntimeAPIKey)
        }.fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var configurationHint: some View {
        if let error = configuration.storageError {
            Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red).lineLimit(2)
        } else if configuration.hasRuntimeAPIKey && configuration.tunnelID.isEmpty {
            Text("Runtime API Key 已保存；仍需要 Tunnel ID。") .font(.caption).foregroundStyle(.orange)
        } else if configuration.hasRuntimeAPIKey {
            Label("已保存 Runtime API Key", systemImage: "key.fill").font(.caption).foregroundStyle(.secondary)
        } else {
            Text("首次保存需要同时填写 Tunnel ID 和 Runtime API Key。") .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var logsWorkspace: some View {
        VStack(spacing: 0) { logControls; Divider(); logContent }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var logControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { Text("Tunnel Live Logs").font(.headline); logFilter; Spacer(minLength: 8); logActions }
            VStack(alignment: .leading, spacing: 10) { HStack { Text("Tunnel Live Logs").font(.headline); Spacer(); logActions }; logFilter }
        }.padding(.horizontal, 20).padding(.vertical, 11)
    }
    private var logFilter: some View {
        Picker("过滤", selection: $filter) {
            Text("All").tag(TunnelManager.LogLevel?.none)
            ForEach(TunnelManager.LogLevel.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 350)
    }
    private var logActions: some View {
        HStack(spacing: 8) {
            Toggle("自动滚动", isOn: $autoScroll).toggleStyle(.checkbox)
            Button("复制全部", action: copyAll).disabled(entries.isEmpty)
            Button("清空显示", role: .destructive, action: manager.clearDisplayedLogs).disabled(manager.logs.isEmpty)
        }.fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var logContent: some View {
        if entries.isEmpty {
            ContentUnavailableView(logEmptyTitle, systemImage: logEmptySymbol, description: Text(logEmptyDescription))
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

    private func logRow(_ entry: TunnelManager.LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(entry.timestamp.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
                Text(entry.level.rawValue.uppercased()).foregroundStyle(logColor(entry.level)).frame(width: 54, alignment: .leading)
                Text(entry.stage).foregroundStyle(.secondary).frame(width: 112, alignment: .leading).lineLimit(1)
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

    private var maskedTunnelID: String {
        let id = configuration.tunnelID
        guard id.count > 16 else { return id.isEmpty ? "—" : id }
        return "\(id.prefix(10))…\(id.suffix(6))"
    }
    private var statusText: String { switch manager.status { case .stopped: "Stopped"; case .starting: "Starting"; case .running: "Running"; case .connected: "Connected"; case .disconnected: "Disconnected"; case .error: "Error"; case .managementPortOccupied: "Port Occupied"; case .stopping: "Stopping" } }
    private var statusSymbol: String { switch manager.status { case .connected: "checkmark.circle.fill"; case .disconnected, .managementPortOccupied, .error: "exclamationmark.triangle.fill"; case .starting, .stopping: "arrow.triangle.2.circlepath"; case .running: "circle.dotted"; case .stopped: "stop.circle" } }
    private var statusColor: Color { switch manager.status { case .connected: .green; case .disconnected, .managementPortOccupied: .orange; case .error: .red; case .stopped, .starting, .running, .stopping: .secondary } }
    private var isError: Bool { if case .error = manager.status { return true }; return false }
    private var showsStatusDiagnostic: Bool {
        switch manager.status {
        case .error, .disconnected: true
        default: false
        }
    }
    private var diagnosticText: String { switch manager.status { case let .error(message), let .disconnected(message): message; default: manager.detail } }
    private var canStart: Bool { switch manager.status { case .stopped, .error, .managementPortOccupied: true; default: false } }
    private var canStop: Bool { manager.processID != nil }
    private var canRestart: Bool { manager.processID != nil }
    private var logEmptyTitle: String {
        switch manager.status {
        case .stopped: return configuration.isConfigured ? "Tunnel 已停止" : "Tunnel 尚未配置"
        case .connected: return "Tunnel 已连接"
        case .error: return "Tunnel 连接失败"
        case .managementPortOccupied: return "管理端口被外部进程占用"
        case .starting: return "正在连接 Secure Tunnel"
        case .running: return "Tunnel 正在建立连接"
        case .disconnected: return "Tunnel 尚未连接"
        case .stopping: return "正在停止 Secure Tunnel"
        }
    }
    private var logEmptyDescription: String {
        if let stage = manager.lastFailureStage { return "失败阶段：\(stage)。\n\(diagnosticText)" }
        switch manager.status {
        case .stopped where !configuration.isConfigured:
            return "请在 Configuration 中填写 Tunnel ID 和 Runtime API Key 后再启动。"
        case .stopped:
            return "Tunnel 配置已保存，但当前没有运行。"
        case .connected:
            return "Secure Tunnel 已连接，等待新的 runtime 日志。"
        case .starting, .running:
            return "正在完成本地健康检查并建立控制平面连接。"
        case .disconnected:
            return diagnosticText
        case .stopping:
            return "正在结束由 JobPipeline 启动的 Tunnel runtime。"
        case .error, .managementPortOccupied:
            return diagnosticText
        }
    }
    private var logEmptySymbol: String { switch manager.status { case .error, .managementPortOccupied: "exclamationmark.triangle"; case .connected: "link"; case .stopped: configuration.isConfigured ? "stop.circle" : "lock"; case .starting, .running, .disconnected, .stopping: "arrow.triangle.2.circlepath" } }
    private func logColor(_ level: TunnelManager.LogLevel) -> Color { switch level { case .info: .secondary; case .warning: .orange; case .error: .red } }
    private func logSummary(for entry: TunnelManager.LogEntry) -> String {
        if entry.stage == "Runtime Output", let message = runtimeField("msg", in: entry.text), !message.isEmpty {
            return message
        }
        return entry.text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
    private func runtimeField(_ name: String, in text: String) -> String? {
        guard let range = text.range(of: "\(name)=") else { return nil }
        let remaining = text[range.upperBound...]
        guard let first = remaining.first else { return nil }
        if first == "\"" || first == "'" {
            let value = remaining.dropFirst()
            guard let end = value.firstIndex(of: first) else { return String(value) }
            return String(value[..<end])
        }
        return String(remaining.prefix { !$0.isWhitespace })
    }
    private func toggleLogDetails(_ id: UUID) {
        if expandedLogEntries.contains(id) { expandedLogEntries.remove(id) }
        else { expandedLogEntries.insert(id) }
    }
    private func copyAll() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entries.map { "\($0.timestamp.formatted(date: .omitted, time: .standard)) [\($0.level.rawValue)] [\($0.stage)] \($0.text)" }.joined(separator: "\n"), forType: .string) }
    private func copyPortDiagnostic() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("lsof -nP -iTCP:38471 -sTCP:LISTEN", forType: .string) }
    private func saveConfiguration() { do { try configuration.save(tunnelID: tunnelIDDraft, runtimeAPIKey: runtimeAPIKeyDraft.isEmpty ? nil : runtimeAPIKeyDraft); runtimeAPIKeyDraft = "" } catch { configurationError = error.localizedDescription } }
    private func updateRuntimeAPIKey() { do { try configuration.updateRuntimeAPIKey(runtimeAPIKeyDraft); runtimeAPIKeyDraft = "" } catch { configurationError = error.localizedDescription } }
    private func deleteConfiguration() { do { manager.stop(); try configuration.deleteConfiguration(); tunnelIDDraft = ""; runtimeAPIKeyDraft = "" } catch { configurationError = error.localizedDescription } }
}
