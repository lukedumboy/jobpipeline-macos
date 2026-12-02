//
//  SafariExtensionViewController.swift
//  JobPipelineNativeSafariExtension
//
//  Created by Luke on 11/22/26.
//

import AppKit
import Combine
import SafariServices
import SwiftUI

final class SafariExtensionViewController: SFSafariExtensionViewController {

    static let shared: SafariExtensionViewController = {
        let shared = SafariExtensionViewController()
        shared.preferredContentSize = NSSize(width: NativePopoverLayout.width, height: NativePopoverLayout.height)
        return shared
    }()

    private let viewModel = NativePopoverViewModel()

    override func loadView() {
        let hostingView = FocusablePopoverHostingView(rootView: NativePopoverContentView(viewModel: viewModel))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        view = hostingView
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        JobCaptureTrace.log(stage: "popover_opened", status: "waiting")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view.window?.makeFirstResponder(self.view)
        }
        viewModel.refresh()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        JobCaptureTrace.log(
            stage: "popover_closed",
            requestId: viewModel.activeRequestId,
            status: viewModel.isLoading ? "waiting" : "success"
        )
    }

    func receiveCaptureResult(requestId: String?, result: Any?, errorCode: String?) {
        DispatchQueue.main.async { [weak self] in
            self?.viewModel.receiveCaptureResult(requestId: requestId, result: result, errorCode: errorCode)
        }
    }

    func receiveRawDOMExport(requestId: String?, payload: Any?, errorCode: String?) {
        DispatchQueue.main.async { [weak self] in
            self?.viewModel.receiveRawDOMExport(requestId: requestId, payload: payload, errorCode: errorCode)
        }
    }
}

private final class FocusablePopoverHostingView<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool { true }
}

private enum NativePopoverLayout {
    static let width: CGFloat = 420
    static let height: CGFloat = 520
}

private struct NativePopoverContentView: View {
    @ObservedObject var viewModel: NativePopoverViewModel

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

            Divider()

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: NativePopoverLayout.width, height: NativePopoverLayout.height, alignment: .topLeading)
        .background(Color.clear)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "briefcase")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 42, height: 42)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("capture.title")
                    .font(.title2.weight(.semibold))
                Text("capture.subtitle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(action: viewModel.refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.body.weight(.medium))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .help("capture.refresh.help")
            .accessibilityLabel("capture.refresh.help")
            .disabled(viewModel.isLoading)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .idle, .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("capture.loading")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case let .unavailable(message):
            VStack(alignment: .leading, spacing: 8) {
                Text("capture.unavailable")
                    .font(.headline)
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

        case let .failed(message):
            VStack(alignment: .leading, spacing: 14) {
                Text("capture.read.failed")
                    .font(.headline)
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                NativeRawDOMExportControl(viewModel: viewModel)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

        case let .loaded(extraction):
            NativeJobDetailsView(extraction: extraction, viewModel: viewModel)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct NativeJobDetailsView: View {
    let extraction: NativeExtractionResult
    @ObservedObject var viewModel: NativePopoverViewModel

    private var job: NativeJobSummary { NativeJobSummary(extraction: extraction) }
    private var supplementalDetails: [NativeSupplementalDetail] {
        var details: [NativeSupplementalDetail] = []
        if let recruiter = job.recruiter {
            details.append(.init(title: String(localized: "posting.recruiter"), systemImage: "person", value: recruiter))
        }
        if let address = job.address {
            details.append(.init(title: String(localized: "posting.address"), systemImage: "mappin.and.ellipse", value: address))
        }
        let companyInfo = [extraction.company.sizeText, extraction.company.industryText, extraction.company.financingText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            .joined(separator: " · ")
        if !companyInfo.isEmpty {
            details.append(.init(title: String(localized: "posting.companyInformation"), systemImage: "building.2", value: companyInfo))
        }
        return details
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    summary

                    if !supplementalDetails.isEmpty {
                        supplementalInformation
                    }

                    jobDescription

                    if extraction.metadata.status == "partial" {
                        Label("posting.partial", systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            actionBar
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(job.company)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Text(job.title)
                .font(.title2.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            salaryText

            HStack(alignment: .top, spacing: 7) {
                NativeRequirementChip(text: job.location, systemImage: "mappin")
                NativeRequirementChip(text: job.experience, systemImage: "briefcase")
                NativeRequirementChip(text: job.education, systemImage: "graduationcap")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var salaryText: some View {
        if let salary = job.salary, !salary.isEmpty {
            Text(salary)
                .font(.title3.weight(.medium))
                .foregroundStyle(.tint)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var supplementalInformation: some View {
        VStack(spacing: 0) {
            ForEach(Array(supplementalDetails.enumerated()), id: \.element.id) { index, detail in
                if index > 0 {
                    Divider()
                        .padding(.leading, 34)
                }
                NativeSupplementalRow(detail: detail)
                    .padding(.vertical, 9)
            }
        }
        .padding(.horizontal, 14)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.06))
        }
    }

    @ViewBuilder
    private var jobDescription: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("posting.description")
                    .font(.title3.weight(.semibold))
                Spacer()
                if extraction.job.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    Button {
                        viewModel.toggleDescription()
                    } label: {
                        Label(viewModel.isDescriptionExpanded ? String(localized: "action.collapse") : String(localized: "action.expand"), systemImage: viewModel.isDescriptionExpanded ? "chevron.up" : "chevron.down")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }

            if let description = extraction.job.description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
                Text(description)
                    .font(.body)
                    .lineSpacing(3)
                    .lineLimit(viewModel.isDescriptionExpanded ? nil : 5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("posting.description.missing")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actionBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button(action: viewModel.copyJobInfo) {
                    Label("action.copyJob", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, minHeight: 34)

                Button(action: viewModel.saveToInbox) {
                    if viewModel.isSavingToInbox {
                        Label("inbox.saving", systemImage: "tray.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    } else {
                        Label(viewModel.inboxSaveButtonTitle, systemImage: "tray.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!viewModel.canSaveToInbox)
                .frame(maxWidth: .infinity, minHeight: 34)
            }
            .controlSize(.large)

            NativeActionFeedback(
                message: actionFeedback.message,
                systemImage: actionFeedback.systemImage,
                color: actionFeedback.color
            )
            .frame(minHeight: 18, alignment: .top)

            Divider()

            NativeRawDOMExportControl(viewModel: viewModel)
        }
    }

    private var actionFeedback: NativeActionFeedback.Value {
        switch viewModel.inboxSaveState {
        case .idle:
            if let copyFeedback = viewModel.copyFeedback {
                return .init(message: copyFeedback, systemImage: "checkmark.circle.fill", color: .secondary)
            }
            return .init(message: String(localized: "inbox.ready"), systemImage: "checkmark.circle", color: .secondary)
        case .saving:
            return .init(message: String(localized: "inbox.saving.feedback"), systemImage: "arrow.triangle.2.circlepath", color: .secondary)
        case let .saved(message):
            return .init(message: message, systemImage: "checkmark.circle.fill", color: .green)
        case let .enriched(message):
            return .init(message: message, systemImage: "checkmark.circle.fill", color: .green)
        case let .existing(message):
            return .init(message: message, systemImage: "tray.full", color: .secondary)
        case let .failed(message):
            return .init(message: message, systemImage: "exclamationmark.circle.fill", color: .red)
        }
    }
}

private struct NativeRawDOMExportControl: View {
    @ObservedObject var viewModel: NativePopoverViewModel

    var body: some View {
        Button(action: viewModel.exportRawDOM) {
            HStack(spacing: 8) {
                if viewModel.isExportingRawDOM {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                }
                Text(viewModel.rawDOMExportButtonTitle)
                Spacer(minLength: 6)
                if !viewModel.isExportingRawDOM {
                    Image(systemName: "arrow.down.to.line.compact")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .disabled(viewModel.isExportingRawDOM)
        .help("export.help")

        if let feedback = viewModel.rawDOMExportFeedback {
            NativeActionFeedback(
                message: feedback.message,
                systemImage: feedback.systemImage,
                color: feedback.color
            )
            .frame(minHeight: 18, alignment: .top)
        }
    }
}

private struct NativeRequirementChip: View {
    let text: String?
    let systemImage: String

    var body: some View {
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            Label(text, systemImage: systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary, in: Capsule())
        }
    }
}

private struct NativeSupplementalDetail: Identifiable {
    let title: String
    let systemImage: String
    let value: String

    var id: String { title }
}

private struct NativeSupplementalRow: View {
    let detail: NativeSupplementalDetail

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: detail.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .center)
            Text(detail.title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
            Text(detail.value)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NativeActionFeedback: View {
    struct Value {
        let message: String
        let systemImage: String
        let color: Color
    }

    let message: String
    let systemImage: String
    let color: Color

    var body: some View {
        Label(message, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .help(message)
    }
}

@MainActor
private final class NativePopoverViewModel: ObservableObject {
    enum State {
        case idle
        case loading
        case unavailable(String)
        case failed(String)
        case loaded(NativeExtractionResult)
    }

    enum InboxSaveState: Equatable {
        case idle
        case saving
        case saved(String)
        case enriched(String)
        case existing(String)
        case failed(String)
    }

    enum RawDOMExportState: Equatable {
        case idle
        case exporting
        case succeeded(String)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var isDescriptionExpanded = false
    @Published private(set) var copyFeedback: String?
    @Published private(set) var inboxSaveState: InboxSaveState = .idle
    @Published private(set) var rawDOMExportState: RawDOMExportState = .idle
    private var pendingRequestId: String?
    private var pendingRawDOMExportRequestId: String?
    private var activeInboxOperationID: String?
    private let inboxClient = NativeJobInboxClient()

    var activeRequestId: String? { pendingRequestId }

    var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    var isSavingToInbox: Bool {
        if case .saving = inboxSaveState { return true }
        return false
    }

    var isExportingRawDOM: Bool {
        if case .exporting = rawDOMExportState { return true }
        return false
    }

    var rawDOMExportButtonTitle: String {
        isExportingRawDOM ? String(localized: "export.exporting") : String(localized: "export.action")
    }

    var rawDOMExportFeedback: NativeActionFeedback.Value? {
        switch rawDOMExportState {
        case .idle, .exporting:
            return nil
        case let .succeeded(message):
            return .init(message: message, systemImage: "checkmark.circle.fill", color: .green)
        case let .failed(message):
            return .init(message: message, systemImage: "exclamationmark.circle.fill", color: .red)
        }
    }

    var canSaveToInbox: Bool {
        guard case .loaded = state else { return false }
        switch inboxSaveState {
        case .idle, .failed:
            return true
        case .saving, .saved, .enriched, .existing:
            return false
        }
    }

    var inboxSaveButtonTitle: String {
        switch inboxSaveState {
        case .idle, .failed: String(localized: "inbox.save")
        case .saving: String(localized: "inbox.saving")
        case .saved: String(localized: "inbox.saved")
        case .enriched: String(localized: "inbox.enriched")
        case .existing: String(localized: "inbox.existing")
        }
    }

    var inboxSaveFeedback: String? {
        switch inboxSaveState {
        case .idle, .saving: nil
        case let .saved(message), let .enriched(message), let .existing(message), let .failed(message): message
        }
    }

    func refresh() {
        let requestId = UUID().uuidString
        JobCaptureTrace.beginRequest(requestId)
        pendingRequestId = requestId
        isDescriptionExpanded = false
        copyFeedback = nil
        inboxSaveState = .idle
        rawDOMExportState = .idle
        activeInboxOperationID = nil
        state = .loading
        JobCaptureTrace.log(stage: "ui_state_updated", requestId: requestId, status: "waiting")
        scheduleTimeout(for: requestId)

        SFSafariApplication.getActiveWindow { [weak self] window in
            guard let self else { return }
            guard let window else {
                Task { @MainActor [weak self] in
                    self?.updateState(for: requestId, to: .unavailable(String(localized: "capture.error.window")), errorCode: "active_window_unavailable")
                }
                return
            }
            window.getActiveTab { [weak self] tab in
                guard let self else { return }
                guard let tab else {
                    Task { @MainActor [weak self] in
                        self?.updateState(for: requestId, to: .unavailable(String(localized: "capture.error.tab")), errorCode: "active_tab_unavailable")
                    }
                    return
                }
                tab.getActivePage { [weak self] page in
                    guard let self else { return }
                    guard let page else {
                        Task { @MainActor [weak self] in
                            self?.updateState(for: requestId, to: .unavailable(String(localized: "capture.error.page")), errorCode: "active_page_unavailable")
                        }
                        return
                    }
                    page.getPropertiesWithCompletionHandler { [weak self] properties in
                        guard let self else { return }
                        guard let host = properties?.url?.host?.lowercased(), host == "zhipin.com" || host.hasSuffix(".zhipin.com") else {
                            Task { @MainActor [weak self] in
                                self?.updateState(for: requestId, to: .unavailable(String(localized: "capture.error.unsupportedPage")), errorCode: "unsupported_page")
                            }
                            return
                        }
                        JobCaptureTrace.log(stage: "active_page_resolved", requestId: requestId, status: "success")
                        JobCaptureTrace.log(stage: "dispatch_invoked", requestId: requestId, status: "waiting")
                        page.dispatchMessageToScript(withName: "jobPipeline.native.capture", userInfo: ["requestId": requestId])
                    }
                }
            }
        }
    }

    func receiveCaptureResult(requestId: String?, result: Any?, errorCode: String?) {
        guard requestId == pendingRequestId else { return }
        guard errorCode == nil, let result else {
            state = .failed(String(localized: "capture.error.noResponse"))
            pendingRequestId = nil
            JobCaptureTrace.log(stage: "ui_state_updated", requestId: requestId, status: "failure", errorCode: errorCode ?? "native_capture_response_missing")
            return
        }

        do {
            let data = try JSONSerialization.data(withJSONObject: result)
            let extraction = try JSONDecoder().decode(NativeExtractionResult.self, from: data)
            guard extraction.metadata.status != "error" else {
                state = .failed(extraction.metadata.errors.first.map { String(localized: "capture.error.readDiagnostic", defaultValue: "Couldn’t read job details: \($0)") } ?? String(localized: "capture.error.noJob"))
                pendingRequestId = nil
                JobCaptureTrace.log(stage: "ui_state_updated", requestId: requestId, status: "failure", errorCode: extraction.metadata.errors.first ?? "native_capture_error")
                return
            }
            state = .loaded(extraction)
            inboxSaveState = .idle
            JobCaptureTrace.log(stage: "ui_state_updated", requestId: requestId, status: "success")
        } catch {
            state = .failed(String(localized: "capture.error.invalidData"))
            JobCaptureTrace.log(stage: "ui_state_updated", requestId: requestId, status: "failure", errorCode: "native_capture_decode_failed")
        }
        pendingRequestId = nil
    }

    func toggleDescription() {
        isDescriptionExpanded.toggle()
    }

    func copyJobInfo() {
        guard case let .loaded(extraction) = state else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(extraction.humanReadableText, forType: .string) {
            copyFeedback = String(localized: "copy.succeeded")
        } else {
            copyFeedback = String(localized: "copy.failed")
        }
    }

    func exportRawDOM() {
        guard !isExportingRawDOM else { return }
        let requestId = UUID().uuidString
        pendingRawDOMExportRequestId = requestId
        rawDOMExportState = .exporting
        JobCaptureTrace.log(stage: "raw_dom_export_started", requestId: requestId, status: "waiting")

        SFSafariApplication.getActiveWindow { [weak self] window in
            guard let self else { return }
            guard let window else {
                Task { @MainActor [weak self] in
                    self?.finishRawDOMExport(requestId: requestId, result: .failure(.activeWindowUnavailable))
                }
                return
            }
            window.getActiveTab { [weak self] tab in
                guard let self else { return }
                guard let tab else {
                    Task { @MainActor [weak self] in
                        self?.finishRawDOMExport(requestId: requestId, result: .failure(.activeTabUnavailable))
                    }
                    return
                }
                tab.getActivePage { [weak self] page in
                    guard let self else { return }
                    guard let page else {
                        Task { @MainActor [weak self] in
                            self?.finishRawDOMExport(requestId: requestId, result: .failure(.activePageUnavailable))
                        }
                        return
                    }
                    page.getPropertiesWithCompletionHandler { [weak self] properties in
                        guard let self else { return }
                        guard let host = properties?.url?.host?.lowercased(), host == "zhipin.com" || host.hasSuffix(".zhipin.com") else {
                            Task { @MainActor [weak self] in
                                self?.finishRawDOMExport(requestId: requestId, result: .failure(.unsupportedPage))
                            }
                            return
                        }
                        JobCaptureTrace.log(stage: "raw_dom_dispatch_invoked", requestId: requestId, status: "waiting")
                        page.dispatchMessageToScript(withName: "jobPipeline.native.exportRawDOM", userInfo: ["requestId": requestId])
                    }
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard self?.pendingRawDOMExportRequestId == requestId else { return }
            self?.finishRawDOMExport(requestId: requestId, result: .failure(.pageScriptTimeout))
        }
    }

    func receiveRawDOMExport(requestId: String?, payload: Any?, errorCode: String?) {
        guard requestId == pendingRawDOMExportRequestId else { return }
        guard errorCode == nil, let payload else {
            finishRawDOMExport(requestId: requestId ?? "", result: .failure(.invalidResponse))
            return
        }

        do {
            let exportedFile = try NativeRawDOMExporter.export(payload: payload)
            NSWorkspace.shared.activateFileViewerSelecting([exportedFile])
            finishRawDOMExport(
                requestId: requestId ?? "",
                result: .success(String(localized: "export.succeeded"))
            )
        } catch let error as NativeRawDOMExporter.Error {
            finishRawDOMExport(requestId: requestId ?? "", result: .failure(error))
        } catch {
            finishRawDOMExport(requestId: requestId ?? "", result: .failure(.writeFailed))
        }
    }

    func saveToInbox() {
        guard case let .loaded(extraction) = state, canSaveToInbox else { return }
        inboxSaveState = .saving
        copyFeedback = nil
        let capturedAt = extraction.metadata.extractedAt ?? ISO8601DateFormatter().string(from: Date())
        let operationID = inboxClient.save(posting: extraction.inboxPosting, capturedAt: capturedAt, companyNameSource: extraction.metadata.companyNameSource) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(response):
                self.activeInboxOperationID = nil
                switch response.status {
                case .created:
                    self.inboxSaveState = .saved(Self.createdFeedback(similarCount: response.similarInboxIDs.count))
                    JobCaptureTrace.log(stage: "inbox_save_ui_updated", requestId: response.operationID, status: "success")
                case .existing:
                    self.inboxSaveState = .existing(Self.existingFeedback(conflicts: response.conflictingFields ?? []))
                    JobCaptureTrace.log(stage: "inbox_save_ui_updated", requestId: response.operationID, status: "success")
                case .enriched:
                    self.inboxSaveState = .enriched(Self.enrichedFeedback(
                        fields: response.enrichedFields ?? [], conflicts: response.conflictingFields ?? []
                    ))
                    JobCaptureTrace.log(stage: "inbox_save_ui_updated", requestId: response.operationID, status: "success")
                case .failed:
                    self.inboxSaveState = .failed(Self.saveFailureFeedback(code: response.errorCode, diagnostic: response.message))
                    JobCaptureTrace.log(stage: "inbox_save_ui_updated", requestId: response.operationID, status: "failure", errorCode: response.errorCode ?? "save_failed")
                }
            case let .failure(error):
                let operationID = self.activeInboxOperationID
                self.activeInboxOperationID = nil
                self.inboxSaveState = .failed(error.localizedDescription)
                JobCaptureTrace.log(stage: "inbox_save_ui_updated", requestId: operationID, status: "failure", errorCode: "transport_failure")
            }
        }
        activeInboxOperationID = operationID
        JobCaptureTrace.log(
            stage: "inbox_save_request_created",
            requestId: operationID,
            status: operationID == nil ? "failure" : "waiting",
            errorCode: operationID == nil ? "request_enqueue_failed" : nil
        )
    }

    private static func createdFeedback(similarCount: Int) -> String {
        guard similarCount > 0 else { return String(localized: "inbox.feedback.created") }
        return String(localized: "inbox.feedback.created.similar", defaultValue: "Saved to Job Inbox. Found \(similarCount) similar records.")
    }

    private static func existingFeedback(conflicts: [String]) -> String {
        guard !conflicts.isEmpty else { return String(localized: "inbox.feedback.existing") }
        let fields = conflicts.formatted(.list(type: .and))
        return String(localized: "inbox.feedback.existing.conflicts", defaultValue: "Already in Job Inbox. Kept existing data: \(fields).")
    }

    private static func enrichedFeedback(fields: [String], conflicts: [String]) -> String {
        let fieldList = fields.formatted(.list(type: .and))
        let conflictList = conflicts.formatted(.list(type: .and))
        if fields.isEmpty {
            guard !conflicts.isEmpty else { return String(localized: "inbox.feedback.enriched") }
            return String(localized: "inbox.feedback.enriched.conflictsOnly", defaultValue: "Updated the Inbox record. Kept existing data: \(conflictList).")
        }
        if conflicts.isEmpty {
            return String(localized: "inbox.feedback.enriched.fields", defaultValue: "Updated \(fields.count) fields: \(fieldList).")
        }
        return String(localized: "inbox.feedback.enriched.fieldsAndConflicts", defaultValue: "Updated \(fields.count) fields: \(fieldList). Kept existing data: \(conflictList).")
    }

    private static func saveFailureFeedback(code: String?, diagnostic: String?) -> String {
        switch code {
        case "invalid_request": return String(localized: "inbox.error.invalidRequest")
        case "unsupported_protocol_version": return String(localized: "inbox.error.protocolVersion")
        case "no_open_project": return String(localized: "inbox.error.noProject")
        case "project_read_only", "permission_denied": return String(localized: "inbox.error.readOnly")
        case "workspace_unavailable": return String(localized: "inbox.error.workspaceUnavailable")
        case "stale_inbox": return String(localized: "inbox.error.stale")
        case "item_not_found": return String(localized: "inbox.error.notFound")
        case "validation_error":
            if let diagnostic, !diagnostic.isEmpty {
                return String(localized: "inbox.error.validationDiagnostic", defaultValue: "Job data failed validation: \(diagnostic)")
            }
            return String(localized: "inbox.error.validation")
        default:
            if let detail = diagnostic?.nilIfEmpty ?? code?.nilIfEmpty {
                return String(localized: "inbox.error.saveDiagnostic", defaultValue: "Couldn’t save to Job Inbox: \(detail)")
            }
            return String(localized: "inbox.error.save")
        }
    }

    private func scheduleTimeout(for requestId: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard self?.pendingRequestId == requestId else { return }
            JobCaptureTrace.log(stage: "request_timeout", requestId: requestId, status: "failure", errorCode: "page_script_timeout")
            self?.updateState(for: requestId, to: .failed(String(localized: "capture.error.scriptTimeout")), errorCode: "page_script_timeout")
        }
    }

    private func finishRawDOMExport(requestId: String, result: Result<String, NativeRawDOMExporter.Error>) {
        guard pendingRawDOMExportRequestId == requestId else { return }
        pendingRawDOMExportRequestId = nil
        switch result {
        case let .success(message):
            rawDOMExportState = .succeeded(message)
            JobCaptureTrace.log(stage: "raw_dom_export_finished", requestId: requestId, status: "success")
        case let .failure(error):
            rawDOMExportState = .failed(error.localizedDescription)
            JobCaptureTrace.log(stage: "raw_dom_export_finished", requestId: requestId, status: "failure", errorCode: error.code)
        }
    }

    private func updateState(for requestId: String, to newState: State, errorCode: String? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingRequestId == requestId else { return }
            self.state = newState
            self.pendingRequestId = nil
            let status: String
            switch newState {
            case .unavailable, .failed:
                status = "failure"
            case .idle, .loading:
                status = "waiting"
            case .loaded:
                status = "success"
            }
            JobCaptureTrace.log(stage: "ui_state_updated", requestId: requestId, status: status, errorCode: errorCode)
        }
    }
}

private enum NativeRawDOMExporter {
    enum Error: LocalizedError {
        case activeWindowUnavailable
        case activeTabUnavailable
        case activePageUnavailable
        case unsupportedPage
        case pageScriptTimeout
        case invalidResponse
        case appGroupUnavailable
        case malformedPayload
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .activeWindowUnavailable: String(localized: "capture.error.window")
            case .activeTabUnavailable: String(localized: "capture.error.tab")
            case .activePageUnavailable: String(localized: "capture.error.page")
            case .unsupportedPage: String(localized: "export.error.unsupportedPage")
            case .pageScriptTimeout: String(localized: "capture.error.scriptTimeout")
            case .invalidResponse: String(localized: "export.error.invalidResponse")
            case .appGroupUnavailable: String(localized: "export.error.noFolder")
            case .malformedPayload: String(localized: "export.error.incompleteDOM")
            case .writeFailed: String(localized: "export.error.write")
            }
        }

        var code: String {
            switch self {
            case .activeWindowUnavailable: "active_window_unavailable"
            case .activeTabUnavailable: "active_tab_unavailable"
            case .activePageUnavailable: "active_page_unavailable"
            case .unsupportedPage: "unsupported_page"
            case .pageScriptTimeout: "page_script_timeout"
            case .invalidResponse: "invalid_response"
            case .appGroupUnavailable: "app_group_unavailable"
            case .malformedPayload: "malformed_payload"
            case .writeFailed: "write_failed"
            }
        }
    }

    static func export(payload: Any, fileManager: FileManager = .default) throws -> URL {
        guard let payload = payload as? [String: Any],
              let html = payload["html"] as? String else {
            throw Error.malformedPayload
        }
        guard let containerURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: "group.com.example.JobPipeline") else {
            throw Error.appGroupUnavailable
        }

        let exportsURL = containerURL.appendingPathComponent("JobCaptureExports", isDirectory: true)
        try fileManager.createDirectory(at: exportsURL, withIntermediateDirectories: true)
        let finalURL = uniqueFileURL(named: "BOSS-DOM-\(filenameDateStamp()).html", in: exportsURL, fileManager: fileManager)
        do {
            try Data(html.utf8).write(to: finalURL, options: .atomic)
            return finalURL
        } catch {
            throw Error.writeFailed
        }
    }

    private static func filenameDateStamp() -> String {
        let output = DateFormatter()
        output.locale = Locale(identifier: "en_US_POSIX")
        output.dateFormat = "yyyyMMdd-HHmmss"
        return output.string(from: Date())
    }

    private static func uniqueFileURL(named baseName: String, in parentURL: URL, fileManager: FileManager) -> URL {
        let fileExtension = URL(fileURLWithPath: baseName).pathExtension
        let stem = URL(fileURLWithPath: baseName).deletingPathExtension().lastPathComponent
        var candidate = parentURL.appendingPathComponent(baseName, isDirectory: false)
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = parentURL.appendingPathComponent("\(stem)-\(suffix).\(fileExtension)", isDirectory: false)
            suffix += 1
        }
        return candidate
    }
}

private struct NativeJobSummary {
    let title: String
    let company: String
    let salary: String?
    let location: String?
    let experience: String?
    let education: String?
    let recruiter: String?
    let address: String?

    var hasAdditionalDetails: Bool {
        [recruiter, address].contains { $0 != nil }
    }

    init(extraction: NativeExtractionResult) {
        title = extraction.job.title ?? String(localized: "posting.title.missing")
        company = extraction.company.name ?? extraction.company.shortName ?? String(localized: "posting.company.missing")
        salary = extraction.job.salaryText
        location = extraction.job.locationText
        experience = extraction.job.experienceText
        education = extraction.job.educationText
        let recruiterName = extraction.recruiter.name
        let recruiterTitle = extraction.recruiter.title
        let recruiterCompany = extraction.recruiter.companyText
        let nameAndTitle = [recruiterName, recruiterTitle].compactMap { $0 }.joined(separator: " · ")
        recruiter = [nameAndTitle.isEmpty ? nil : nameAndTitle, recruiterCompany].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
        address = extraction.workplace.addressText
    }
}

private struct NativeExtractionResult: Decodable {
    struct Job: Decodable {
        let title: String?
        let salaryText: String?
        let locationText: String?
        let experienceText: String?
        let educationText: String?
        let description: String?

        enum CodingKeys: String, CodingKey {
            case title
            case description
            case salaryText = "salary_text"
            case locationText = "location_text"
            case experienceText = "experience_text"
            case educationText = "education_text"
        }
    }

    struct Company: Decodable {
        let name: String?
        let shortName: String?
        let sizeText: String?
        let industryText: String?
        let financingText: String?

        enum CodingKeys: String, CodingKey {
            case name
            case shortName = "short_name"
            case sizeText = "size_text"
            case industryText = "industry_text"
            case financingText = "financing_text"
        }
    }

    struct Recruiter: Decodable {
        let name: String?
        let title: String?
        let companyText: String?

        enum CodingKeys: String, CodingKey {
            case name
            case title
            case companyText = "company_text"
        }
    }

    struct Workplace: Decodable {
        let addressText: String?

        enum CodingKeys: String, CodingKey {
            case addressText = "address_text"
        }
    }

    struct Metadata: Decodable {
        let status: String
        let errors: [String]
        let sourceURL: String?
        let extractedAt: String?
        let companyNameSource: String?

        enum CodingKeys: String, CodingKey {
            case status
            case errors
            case sourceURL = "source_url"
            case extractedAt = "extracted_at"
            case companyNameSource = "company_name_source"
        }
    }

    let job: Job
    let company: Company
    let recruiter: Recruiter
    let workplace: Workplace
    let metadata: Metadata

    var inboxPosting: NativeJobInboxPosting {
        NativeJobInboxPosting(
            job: .init(title: job.title, salaryText: job.salaryText, locationText: job.locationText, experienceText: job.experienceText, educationText: job.educationText, description: job.description, pageTags: nil),
            company: .init(name: company.name, shortName: company.shortName, sizeText: company.sizeText, industryText: company.industryText, financingText: company.financingText),
            recruiter: .init(name: recruiter.name, title: recruiter.title, companyText: recruiter.companyText),
            workplace: .init(addressText: workplace.addressText),
            metadata: .init(sourceURL: metadata.sourceURL, extractedAt: metadata.extractedAt, status: metadata.status, schemaVersion: "1.0", missingFields: [], errors: metadata.errors)
        )
    }

    var humanReadableText: String {
        let recruiterText = [
            display(recruiter.name),
            recruiter.title.map { "（\($0)）" },
            recruiter.companyText.map { " · \($0)" },
        ].compactMap { $0 }.joined()

        return [
            "BOSS 直聘岗位资料",
            "来源 URL: \(display(metadata.sourceURL))",
            "采集状态: \(metadata.status == "success" ? "核心资料完整" : "核心资料部分缺失")",
            "职位: \(display(job.title))",
            "公司简称: \(display(company.shortName))",
            "公司全称: \(display(company.name))",
            "薪资: \(display(job.salaryText))",
            "地点: \(display(job.locationText))",
            "经验: \(display(job.experienceText))",
            "学历: \(display(job.educationText))",
            "详细地址: \(display(workplace.addressText))",
            "招聘者: \(recruiterText)",
            "融资: \(display(company.financingText))",
            "公司规模: \(display(company.sizeText))",
            "行业: \(display(company.industryText))",
            "",
            "职位描述（原文）:",
            display(job.description),
        ].joined(separator: "\n")
    }

    private func display(_ value: String?) -> String {
        value?.isEmpty == false ? value! : "未提供"
    }
}

private extension NativeExtractionResult.Company {
    var hasAdditionalDetails: Bool {
        [sizeText, industryText, financingText].contains { $0 != nil }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
