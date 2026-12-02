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
        .alert("tunnel.configuration.saveFailed", isPresented: Binding(get: { configurationError != nil }, set: { if !$0 { configurationError = nil } })) {
            Button("action.ok", role: .cancel) { configurationError = nil }
        } message: { Text(configurationError ?? String(localized: "error.unknown")) }
        .confirmationDialog("tunnel.configuration.deleteTitle", isPresented: $showDeleteConfirmation) {
            Button("tunnel.configuration.delete", role: .destructive, action: deleteConfiguration)
            Button("action.cancel", role: .cancel) {}
        } message: { Text("tunnel.configuration.deleteMessage") }
    }

    private var connectionControl: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) { heading; Spacer(minLength: 16); connectionActions }
                VStack(alignment: .leading, spacing: 12) { heading; connectionActions }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    fact(String(localized: "tunnel.configuration.id"), maskedTunnelID, selectable: true)
                    fact(String(localized: "tunnel.runtime"), "v\(manager.runtimeVersion)")
                    fact(String(localized: "tunnel.managementPort"), manager.managementAddress, selectable: true)
                    fact("PID", manager.processID.map(String.init) ?? "—")
                    fact(String(localized: "service.startedAt"), manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—")
                    fact(String(localized: "tunnel.lastConnected"), manager.lastConnectedAt?.formatted(date: .abbreviated, time: .standard) ?? "—")
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 0) { fact(String(localized: "tunnel.configuration.id"), maskedTunnelID, selectable: true); fact(String(localized: "tunnel.runtime"), "v\(manager.runtimeVersion)") }
                    HStack(spacing: 0) { fact(String(localized: "tunnel.managementPort"), manager.managementAddress, selectable: true); fact("PID", manager.processID.map(String.init) ?? "—") }
                    HStack(spacing: 0) { fact(String(localized: "service.startedAt"), manager.runningSince?.formatted(date: .abbreviated, time: .standard) ?? "—"); fact(String(localized: "tunnel.lastConnected"), manager.lastConnectedAt?.formatted(date: .abbreviated, time: .standard) ?? "—") }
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
            Text("page.secureTunnel").font(.title2.weight(.semibold))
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
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 18)
    }

    @ViewBuilder private var diagnostics: some View {
        if case .managementPortOccupied = manager.status {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(String(localized: "tunnel.port.occupiedDetail", defaultValue: "Another process is using \(manager.managementAddress).")).font(.callout)
                Spacer(minLength: 8)
                Button("action.copyDiagnosticCommand", action: copyPortDiagnostic).controlSize(.small)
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
                Label("tunnel.configuration.title", systemImage: "key") .font(.headline)
                Text(configuration.isConfigured ? String(localized: "tunnel.configuration.configured") : String(localized: "tunnel.configuration.notConfigured"))
                    .font(.caption.weight(.medium)).foregroundStyle(configuration.isConfigured ? Color.green : Color.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background((configuration.isConfigured ? Color.green : Color.secondary).opacity(0.13), in: Capsule())
                Spacer()
                Button {
                    configurationExpanded.toggle()
                } label: {
                    Label(configurationExpanded ? String(localized: "action.collapse") : String(localized: "action.expand"), systemImage: configurationExpanded ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                Link("tunnel.configuration.help", destination: URL(string: "https://developers.openai.com/api/docs/guides/secure-mcp-tunnels")!).font(.callout)
            }
            if configurationExpanded {
                Text("tunnel.configuration.storageHelp")
                    .font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        TextField("tunnel.configuration.id", text: $tunnelIDDraft).textFieldStyle(.roundedBorder).frame(minWidth: 230, maxWidth: 420)
                        SecureField("tunnel.configuration.apiKey", text: $runtimeAPIKeyDraft).textFieldStyle(.roundedBorder).frame(minWidth: 230, maxWidth: 420)
                    }
                    VStack(spacing: 8) {
                        TextField("tunnel.configuration.id", text: $tunnelIDDraft).textFieldStyle(.roundedBorder)
                        SecureField("tunnel.configuration.apiKey", text: $runtimeAPIKeyDraft).textFieldStyle(.roundedBorder)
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
            Button("tunnel.configuration.save", action: saveConfiguration)
            Button("tunnel.configuration.updateKey", action: updateRuntimeAPIKey).disabled(runtimeAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("tunnel.configuration.delete", role: .destructive) { showDeleteConfirmation = true }
                .disabled(configuration.tunnelID.isEmpty && !configuration.hasRuntimeAPIKey)
        }.fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var configurationHint: some View {
        if let error = configuration.storageError {
            Label(String(localized: "tunnel.configuration.readFailed", defaultValue: "Could not load saved Tunnel configuration: \(error)"), systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red).lineLimit(2)
        } else if configuration.hasRuntimeAPIKey && configuration.tunnelID.isEmpty {
            Text("tunnel.configuration.keyNeedsID") .font(.caption).foregroundStyle(.orange)
        } else if configuration.hasRuntimeAPIKey {
            Label("tunnel.configuration.keySaved", systemImage: "key.fill").font(.caption).foregroundStyle(.secondary)
        } else {
            Text("tunnel.configuration.firstSave") .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var logsWorkspace: some View {
        VStack(spacing: 0) { logControls; Divider(); logContent }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var logControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { Text("tunnel.logs.live").font(.headline); logFilter; Spacer(minLength: 8); logActions }
            VStack(alignment: .leading, spacing: 10) { HStack { Text("tunnel.logs.live").font(.headline); Spacer(); logActions }; logFilter }
        }.padding(.horizontal, 20).padding(.vertical, 11)
    }
    private var logFilter: some View {
        Picker("logs.filter", selection: $filter) {
            Text("filter.all").tag(TunnelManager.LogLevel?.none)
            ForEach(TunnelManager.LogLevel.allCases, id: \.self) { Text(logLevelTitle($0)).tag(Optional($0)) }
        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 350)
    }
    private var logActions: some View {
        HStack(spacing: 8) {
            Toggle("logs.autoScroll", isOn: $autoScroll).toggleStyle(.checkbox)
            Button("action.copyAll", action: copyAll).disabled(entries.isEmpty)
            Button("action.clearDisplay", role: .destructive, action: manager.clearDisplayedLogs).disabled(manager.logs.isEmpty)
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

    private var maskedTunnelID: String {
        let id = configuration.tunnelID
        guard id.count > 16 else { return id.isEmpty ? "—" : id }
        return "\(id.prefix(10))…\(id.suffix(6))"
    }
    private var statusText: String { switch manager.status { case .stopped: String(localized: "service.status.stopped"); case .starting: String(localized: "service.status.starting"); case .running: String(localized: "service.status.running"); case .connected: String(localized: "tunnel.status.connected"); case .disconnected: String(localized: "tunnel.status.disconnected"); case .error: String(localized: "service.status.error"); case .managementPortOccupied: String(localized: "service.status.portOccupied"); case .stopping: String(localized: "service.status.stopping") } }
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
        case .stopped: return configuration.isConfigured ? String(localized: "tunnel.empty.stopped") : String(localized: "tunnel.empty.notConfigured")
        case .connected: return String(localized: "tunnel.empty.connected")
        case .error: return String(localized: "tunnel.empty.error")
        case .managementPortOccupied: return String(localized: "tunnel.empty.portOccupied")
        case .starting: return String(localized: "tunnel.empty.starting")
        case .running: return String(localized: "tunnel.empty.connecting")
        case .disconnected: return String(localized: "tunnel.empty.disconnected")
        case .stopping: return String(localized: "tunnel.empty.stopping")
        }
    }
    private var logEmptyDescription: String {
        if let stage = manager.lastFailureStage { return String(localized: "tunnel.diagnostics.failureStage", defaultValue: "Failure stage: \(stage)\n\(diagnosticText)") }
        switch manager.status {
        case .stopped where !configuration.isConfigured:
            return String(localized: "tunnel.empty.configureHelp")
        case .stopped:
            return String(localized: "tunnel.empty.stoppedHelp")
        case .connected:
            return String(localized: "tunnel.empty.connectedHelp")
        case .starting, .running:
            return String(localized: "tunnel.empty.connectingHelp")
        case .disconnected:
            return diagnosticText
        case .stopping:
            return String(localized: "tunnel.empty.stoppingHelp")
        case .error, .managementPortOccupied:
            return diagnosticText
        }
    }
    private var logEmptySymbol: String { switch manager.status { case .error, .managementPortOccupied: "exclamationmark.triangle"; case .connected: "link"; case .stopped: configuration.isConfigured ? "stop.circle" : "lock"; case .starting, .running, .disconnected, .stopping: "arrow.triangle.2.circlepath" } }
    private func logLevelTitle(_ level: TunnelManager.LogLevel) -> LocalizedStringKey {
        switch level {
        case .info: "logs.level.info"
        case .warning: "logs.level.warning"
        case .error: "logs.level.error"
        }
    }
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
    private func saveConfiguration() { do { try configuration.save(tunnelID: tunnelIDDraft, runtimeAPIKey: runtimeAPIKeyDraft.isEmpty ? nil : runtimeAPIKeyDraft); runtimeAPIKeyDraft = "" } catch { configurationError = (error as? TunnelConfigurationStore.ConfigurationError)?.displayMessage ?? error.localizedDescription } }
    private func updateRuntimeAPIKey() { do { try configuration.updateRuntimeAPIKey(runtimeAPIKeyDraft); runtimeAPIKeyDraft = "" } catch { configurationError = (error as? TunnelConfigurationStore.ConfigurationError)?.displayMessage ?? error.localizedDescription } }
    private func deleteConfiguration() { do { manager.stop(); try configuration.deleteConfiguration(); tunnelIDDraft = ""; runtimeAPIKeyDraft = "" } catch { configurationError = (error as? TunnelConfigurationStore.ConfigurationError)?.displayMessage ?? error.localizedDescription } }
}
