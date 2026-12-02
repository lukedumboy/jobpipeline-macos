import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CareerDocumentsView: View {
    let snapshot: CareerContextSnapshot?
    @ObservedObject var store: ProjectStore
    let workspace: UUID
    @Binding var hasUnsavedChanges: Bool
    @Binding var externalSaveRequest: UUID?
    @Binding var externalDiscardRequest: UUID?
    let onExternalSaveComplete: (Bool) -> Void

    private enum Selection: Hashable { case profile, document(String) }
    private enum Action { case select(Selection?), create, importFiles, rename }

    private struct Draft {
        let base: CareerDocument
        var markdown: String
        var isDirty: Bool { !markdown.utf8.elementsEqual(base.markdown.utf8) }

        init(_ document: CareerDocument) {
            base = document
            markdown = document.markdown
        }
    }

    @State private var selection: Selection? = .profile
    @State private var documents: [CareerDocumentSummary] = []
    @State private var draft: Draft?
    @State private var pendingAction: Action?
    @State private var showUnsaved = false
    @State private var showDelete = false
    @State private var showTitle = false
    @State private var renaming = false
    @State private var documentTitle = ""
    @State private var errorMessage: String?
    @State private var listReadError: String?
    @State private var detailReadError: String?

    var body: some View {
        PersistentSplitView(
            persistenceKey: "careerDocumentsSplit",
            masterMinimumWidth: 210,
            detailMinimumWidth: 360,
            defaultMasterFraction: 0.29
        ) {
            masterPane
        } detail: {
            detailPane
        }
        .navigationTitle(ProjectPage.careerProfile.title)
        .task(id: store.careerDocumentsChange) { refreshDocuments() }
        .onChange(of: externalSaveRequest) { _, request in
            guard request != nil else { return }
            let saved = saveDraft()
            externalSaveRequest = nil
            onExternalSaveComplete(saved)
        }
        .onChange(of: externalDiscardRequest) { _, request in
            guard request != nil else { return }
            discardDraft()
            externalDiscardRequest = nil
        }
        .confirmationDialog("draft.unsaved.title", isPresented: $showUnsaved) {
            Button("action.save") {
                let action = pendingAction
                pendingAction = nil
                if saveDraft(), let action { perform(action) }
            }.disabled(store.writeAccess != .writable)
            Button("action.discardChanges", role: .destructive) {
                let action = pendingAction
                pendingAction = nil
                discardDraft()
                if let action { perform(action) }
            }
            Button("action.cancel", role: .cancel) { pendingAction = nil }
        } message: {
            Text("career.documents.unsaved.message")
        }
        .confirmationDialog("career.documents.delete.title", isPresented: $showDelete) {
            Button("action.delete", role: .destructive, action: deleteDocument)
            Button("action.cancel", role: .cancel) {}
        } message: {
            Text(draft?.isDirty == true
                 ? LocalizedStringKey("career.documents.delete.draft")
                 : LocalizedStringKey("career.documents.delete.message"))
        }
        .sheet(isPresented: $showTitle) {
            VStack(alignment: .leading, spacing: 16) {
                Text(renaming ? LocalizedStringKey("career.documents.rename") : LocalizedStringKey("career.documents.new"))
                    .font(.headline)
                TextField("career.documents.title", text: $documentTitle)
                HStack {
                    Spacer()
                    Button("action.cancel") { showTitle = false }.keyboardShortcut(.cancelAction)
                    Button(renaming ? LocalizedStringKey("career.documents.rename") : LocalizedStringKey("action.save")) {
                        showTitle = false
                        commitTitle()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(documentTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .alert("career.documents.error.operation", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("action.ok", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var masterPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("career.documents").font(.headline)
                Spacer(minLength: 4)
                Menu {
                    Button("career.documents.new", systemImage: "plus") { request(.create) }
                    Button("career.documents.import", systemImage: "square.and.arrow.down") { request(.importFiles) }
                } label: {
                    Image(systemName: "plus.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("career.documents.actions")
                .help("career.documents.actions")
                .disabled(store.writeAccess != .writable)
            }
            .padding(12)
            Divider()
            List(selection: Binding(get: { selection }, set: { request(.select($0)) })) {
                Label("career.documents.candidate", systemImage: "person.crop.rectangle")
                    .tag(Selection.profile)
                Section("career.documents") {
                    if let listReadError {
                        Text(listReadError).font(.callout).foregroundStyle(.secondary)
                    } else if documents.isEmpty {
                        Text("career.documents.empty").foregroundStyle(.secondary)
                    }
                    ForEach(documents) { item in
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.title).lineLimit(1)
                                Text(Self.displayDate(item.updatedAt)).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "doc.text")
                        }
                        .tag(Selection.document(item.id))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if selection == .profile {
            CareerProfileView(snapshot: snapshot, store: store)
        } else if let draft {
            documentDetail(draft)
        } else if let detailReadError {
            ContentUnavailableView {
                Label("career.documents.error.read", systemImage: "doc.badge.ellipsis")
            } description: {
                Text(detailReadError)
            }
        } else {
            ContentUnavailableView("career.documents.choose", systemImage: "doc.text")
        }
    }

    private func documentDetail(_ draft: Draft) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: draft.base.summary.title).font(.title2.weight(.semibold))
                Spacer(minLength: 4)
                if draft.isDirty {
                    Label("draft.unsaved.title", systemImage: "circle.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("action.save") { _ = saveDraft() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!draft.isDirty || store.writeAccess != .writable)
                Menu {
                    Button("career.documents.copy", action: copyMarkdown)
                    Button(draft.isDirty ? LocalizedStringKey("career.documents.exportDraft") : LocalizedStringKey("career.documents.export"), action: exportMarkdown)
                    Divider()
                    Button("career.documents.rename") { request(.rename) }
                        .disabled(store.writeAccess != .writable)
                    Button("action.delete", role: .destructive) { showDelete = true }
                        .disabled(store.writeAccess != .writable)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("career.documents.actions")
                .help("career.documents.actions")
            }
            .padding(16)
            Divider()
            CareerMarkdownEditor(markdown: Binding(
                get: {
                    guard self.draft?.base.summary.id == draft.base.summary.id else { return draft.markdown }
                    return self.draft?.markdown ?? ""
                },
                set: { newValue in
                    guard self.draft?.base.summary.id == draft.base.summary.id else { return }
                    self.draft?.markdown = newValue
                    hasUnsavedChanges = self.draft?.isDirty == true
                }
            ))
            .id(draft.base.summary.id)
            .disabled(store.writeAccess != .writable)
        }
    }

    private func request(_ action: Action) {
        if case let .select(next) = action, next == selection { return }
        if draft?.isDirty == true {
            pendingAction = action
            showUnsaved = true
        } else {
            perform(action)
        }
    }

    private func perform(_ action: Action) {
        switch action {
        case let .select(next):
            selection = next
            draft = nil
            detailReadError = nil
            refreshSelection()
        case .create:
            renaming = false
            documentTitle = String(localized: "career.documents.untitled")
            showTitle = true
        case .rename:
            guard let draft else { return }
            renaming = true
            documentTitle = draft.base.summary.title
            showTitle = true
        case .importFiles:
            importMarkdown()
        }
    }

    private func refreshDocuments() {
        do {
            documents = try store.careerDocuments(workspace: workspace)
            listReadError = nil
        } catch {
            listReadError = String(localized: "career.documents.error.list", defaultValue: "Could not load documents: \(error.localizedDescription)")
            return
        }
        refreshSelection()
    }

    private func refreshSelection() {
        guard draft?.isDirty != true, case let .document(id)? = selection else { return }
        do {
            let document = try store.careerDocument(id: id, workspace: workspace)
            draft = Draft(document)
            detailReadError = nil
        } catch {
            draft = nil
            detailReadError = error.localizedDescription
        }
    }

    private func commitTitle() {
        do {
            if renaming {
                guard let draft else { return }
                let updated = try update(draft, title: documentTitle)
                self.draft = Draft(updated)
            } else if let document = try store.createCareerDocuments(
                [.init(title: documentTitle, markdown: "")], workspace: workspace
            ).first {
                show(document)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func show(_ document: CareerDocument) {
        selection = .document(document.summary.id)
        detailReadError = nil
        draft = Draft(document)
        hasUnsavedChanges = false
    }

    private func update(_ draft: Draft, title: String) throws -> CareerDocument {
        try store.updateCareerDocument(
            id: draft.base.summary.id, expectedRevision: draft.base.summary.revision,
            input: .init(title: title, markdown: draft.markdown), workspace: workspace
        )
    }

    private func saveDraft() -> Bool {
        guard let draft, draft.isDirty else { return true }
        do {
            self.draft = Draft(try update(draft, title: draft.base.summary.title))
            hasUnsavedChanges = false
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func discardDraft() {
        if let draft { self.draft = Draft(draft.base) }
        hasUnsavedChanges = false
        refreshSelection()
    }

    private func deleteDocument() {
        guard let draft else { return }
        do {
            try store.deleteCareerDocument(id: draft.base.summary.id, expectedRevision: draft.base.summary.revision, workspace: workspace)
            discardDraft()
            perform(.select(nil))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importMarkdown() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "career.documents.import")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = markdownTypes
        guard panel.runModal() == .OK else { return }
        var inputs: [CareerDocumentInput] = []
        for url in panel.urls {
            do {
                inputs.append(try CareerDocumentInput.readMarkdown(at: url))
            } catch {
                let name = url.lastPathComponent
                let reason = error.localizedDescription
                errorMessage = String(localized: "career.documents.error.import", defaultValue: "Could not import \(name): \(reason)")
                return
            }
        }
        do {
            if let document = try store.createCareerDocuments(inputs, workspace: workspace).first {
                show(document)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportMarkdown() {
        guard let draft else { return }
        let panel = NSSavePanel()
        panel.title = draft.isDirty ? String(localized: "career.documents.exportDraft") : String(localized: "career.documents.export")
        panel.allowedContentTypes = Array(markdownTypes.prefix(1))
        let basename = draft.base.summary.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = basename + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard url.pathExtension.lowercased() == "md" else { throw CareerDocumentError.invalidExportExtension }
            try CareerDocumentInput(title: draft.base.summary.title, markdown: draft.markdown).writeMarkdown(to: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyMarkdown() {
        guard let draft else { return }
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.setString(draft.markdown, forType: .string) {
            errorMessage = String(localized: "career.documents.error.copy")
        }
    }

    private var markdownTypes: [UTType] {
        ["md", "markdown"].compactMap { UTType(filenameExtension: $0) }
    }

    private static func displayDate(_ value: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)?.formatted(date: .abbreviated, time: .shortened) ?? value
    }
}

private struct CareerMarkdownEditor: View {
    @Binding var markdown: String

    var body: some View {
        TextEditor(text: $markdown)
            .font(.system(.body, design: .monospaced))
            .accessibilityLabel("career.documents.markdown")
            .padding(12)
    }
}
