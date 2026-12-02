import AppKit
import SwiftUI

struct CareerContextPage<Content: View>: View {
    let snapshot: CareerContextSnapshot?
    let store: ProjectStore
    let page: ProjectPage
    @ViewBuilder let content: (CareerContextSnapshot) -> Content

    var body: some View {
        Group {
            if let snapshot {
                content(snapshot)
            } else {
                unavailable
            }
        }
        .navigationTitle(page.title)
    }

    private var unavailable: some View {
        let error: Error? = {
            do { _ = try store.careerContext(); return nil }
            catch { return error }
        }()
        return ContentUnavailableView {
            Label(title(for: error), systemImage: "person.crop.rectangle")
        } description: {
            Text(description(for: error))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func description(for error: Error?) -> String {
        switch error as? CareerContextReadError {
        case .notInitialized: String(localized: "career.error.notInitialized.description")
        case .migrationRequired: String(localized: "career.error.upgrade.description")
        case .noOpenProject: String(localized: "career.error.noProject.description")
        case nil: error?.localizedDescription ?? String(localized: "career.error.empty.description")
        }
    }

    private func title(for error: Error?) -> LocalizedStringKey {
        switch error as? CareerContextReadError {
        case .notInitialized: "career.error.notInitialized.title"
        case .migrationRequired: "career.error.upgrade.title"
        default: "career.error.read.title"
        }
    }

}

let careerPageInset: CGFloat = 24

func careerReadingPane<Content: View>(
    _ snapshot: CareerContextSnapshot,
    @ViewBuilder content: @escaping (CGFloat) -> Content
) -> some View {
    GeometryReader { proxy in
        // Match the tab inset when a legacy scroller takes space from the viewport.
        let gutter = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            : 0
        let width = max(0, proxy.size.width - 2 * careerPageInset - gutter)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                content(width)
                Divider()
                metadataSection(snapshot)
            }
            .frame(width: width, alignment: .leading)
            .padding(careerPageInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentMargins(.horizontal, 0, for: .scrollContent)
    }
}

func careerTextTabs<Tab: Identifiable & Equatable>(
    _ tabs: [Tab],
    selection: Binding<Tab>,
    title: KeyPath<Tab, LocalizedStringKey>
) -> some View {
    let buttons = HStack(spacing: 18) {
        ForEach(tabs) { item in
            let selected = selection.wrappedValue == item
            Button {
                selection.wrappedValue = item
            } label: {
                Text(item[keyPath: title])
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        if selected {
                            Rectangle().fill(.tint).frame(height: 2)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
    .fixedSize(horizontal: true, vertical: false)

    return ViewThatFits(in: .horizontal) {
        buttons
        ScrollView(.horizontal) { buttons }
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, careerPageInset)
    .frame(maxWidth: .infinity, alignment: .leading)
}

func careerMetadataField(_ title: LocalizedStringKey, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.caption).foregroundStyle(.secondary)
        Text(verbatim: value)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
}

@ViewBuilder
func careerSourceRows(_ source: CareerSourceMetadata) -> some View {
    careerMetadataField("career.metadata.source", source.source)
    if let observedAt = source.observedAt {
        careerMetadataField("career.metadata.observed", observedAt)
    }
    if let precision = source.datePrecision {
        careerMetadataField("career.metadata.sourcePrecision", precision.rawValue)
    }
}

private func metadataSection(_ snapshot: CareerContextSnapshot) -> some View {
    DisclosureGroup("career.redesign.contextDetails") {
        VStack(alignment: .leading, spacing: 6) {
            revisionLabel(snapshot)
            lastUpdatedLabel(snapshot)
            LabeledContent("career.redesign.communicationSchema") {
                Text(snapshot.communicationPolicy.schemaVersion, format: .number)
            }
        }.padding(.top, 6)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .font(.caption)
    .foregroundStyle(.secondary)
}

private func revisionLabel(_ snapshot: CareerContextSnapshot) -> some View {
    HStack(spacing: 6) {
        Text("career.metadata.revision")
        Text(snapshot.revision).monospaced().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(snapshot.revision, forType: .string)
        } label: { Image(systemName: "doc.on.doc") }
        .help("career.metadata.copyRevision")
        .accessibilityLabel("career.metadata.copyRevision")
    }
}

private func lastUpdatedLabel(_ snapshot: CareerContextSnapshot) -> some View {
    HStack(spacing: 6) {
        Text("career.metadata.updated")
        Text(localDate(snapshot.updatedAt)).textSelection(.enabled)
    }
}

private func localDate(_ text: String) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let date = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    guard let date else { return text }
    return date.formatted(date: .abbreviated, time: .shortened)
}

func careerValue(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
}

struct CareerMetadataButton<Details: View>: View {
    @State private var isPresented = false
    @ViewBuilder let details: () -> Details

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .padding(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("career.metadata.entry")
        .help("career.metadata.entry")
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("career.metadata.entry").font(.headline)
                    details()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .frame(width: 300)
            .frame(idealHeight: 210, maxHeight: 340)
        }
    }
}

/// Fits skill labels into rows using the available width, including long titles.
struct CareerSkillWrap: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, layout.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangement(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width <= width ? ideal : subview.sizeThatFits(.init(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: usedWidth, height: y + rowHeight), frames)
    }
}
