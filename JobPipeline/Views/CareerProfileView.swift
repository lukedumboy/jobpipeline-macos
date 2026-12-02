import SwiftUI

struct CareerProfileView: View {
    let snapshot: CareerContextSnapshot?
    let store: ProjectStore
    @State private var profileTab: ProfileTab = .summary

    private enum ProfileTab: CaseIterable, Identifiable {
        case summary, experience, projects, education, skills, languages

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .summary: "career.workspace.summary"
            case .experience: "career.workspace.experience"
            case .projects: "career.profile.projects"
            case .education: "career.profile.education"
            case .skills: "career.profile.skills"
            case .languages: "career.profile.languages"
            }
        }
    }

    var body: some View {
        CareerContextPage(snapshot: snapshot, store: store, page: .careerProfile) { snapshot in
            profilePage(snapshot)
        }
    }

    @ViewBuilder
    private func profilePage(_ snapshot: CareerContextSnapshot) -> some View {
        let profile = snapshot.profile
        if profile == .empty {
            careerReadingPane(snapshot) { _ in
                ContentUnavailableView("career.redesign.profile.empty", systemImage: "person.crop.circle",
                                       description: Text("career.redesign.profile.empty.description"))
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                profileHeader(profile)
                    .padding(.horizontal, careerPageInset)
                    .padding(.vertical, 12)
                careerTextTabs(ProfileTab.allCases, selection: $profileTab, title: \.title)
                Divider()
                careerReadingPane(snapshot) { _ in
                    switch profileTab {
                    case .summary:
                        summary(profile)
                    case .experience:
                        entries("career.profile.work", icon: "building.2", items: profile.workExperience, expandedSpacing: true)
                    case .projects:
                        entries("career.profile.projects", icon: "chevron.left.forwardslash.chevron.right",
                                items: profile.projects, expandedSpacing: true)
                    case .education:
                        entries("career.profile.education", icon: "graduationcap", items: profile.education)
                    case .skills:
                        skills(profile.skills)
                    case .languages:
                        entries("career.profile.languages", icon: "globe", items: profile.languages)
                    }
                }
                .id(profileTab)
            }
        }
    }

    private func profileHeader(_ profile: CandidateProfile) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 26)).foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                if let name = careerValue(profile.basics.fullName) {
                    Text(name).font(.title2.bold())
                }
                if let title = careerValue(profile.basics.currentTitle) { Text(title).font(.headline) }
                if let location = careerValue(profile.basics.location) {
                    Label(location, systemImage: "mappin").foregroundStyle(.secondary)
                }
                if careerValue(profile.basics.fullName) == nil, careerValue(profile.basics.currentTitle) == nil,
                   careerValue(profile.basics.location) == nil {
                    Text("career.empty").foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    private func summary(_ profile: CandidateProfile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("career.redesign.professionalSummary").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let summary = careerValue(profile.careerSummary) {
                profileText(summary)
            } else {
                Text("career.profile.noSummary").foregroundStyle(.secondary)
            }
        }
    }

    private func entries(
        _ title: LocalizedStringKey, icon: String, items: [CandidateProfileEntry],
        expandedSpacing: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if items.isEmpty {
                Text("career.empty").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider().padding(.vertical, expandedSpacing ? 11 : 7)
                        }
                        entryRow(item, icon: icon, expandedSpacing: expandedSpacing)
                    }
                }
            }
        }
    }

    private func profileText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.body)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 860, alignment: .leading)
            .textSelection(.enabled)
    }

    private func skills(_ items: [CandidateProfileEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("career.profile.skills").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if items.isEmpty {
                Text("career.empty").foregroundStyle(.secondary)
            } else {
                CareerSkillWrap {
                    ForEach(items) { item in
                        Text(entryTitle(item))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.quaternary, in: Capsule())
                    }
                }
                DisclosureGroup("career.redesign.skillDetails") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(items) { entryRow($0, icon: "square.stack.3d.up") }
                    }
                    .padding(.top, 8)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private func entryTitle(_ item: CandidateProfileEntry) -> String {
        careerValue(item.title) ?? String(localized: "career.profile.untitled")
    }

    private func entryRow(_ item: CandidateProfileEntry, icon: String, expandedSpacing: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 32)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: expandedSpacing ? 10 : 5) {
                HStack(alignment: .top, spacing: 10) {
                    entryHeading(item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CareerMetadataButton {
                        careerMetadataField("career.metadata.id", item.id)
                        careerSourceRows(item.source)
                        if let start = item.startDate {
                            careerMetadataField("career.metadata.startPrecision", start.precision.rawValue)
                        }
                        if let end = item.endDate {
                            careerMetadataField("career.metadata.endPrecision", end.precision.rawValue)
                        }
                    }
                }
                entryDetails(item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func entryHeading(_ item: CandidateProfileEntry) -> some View {
        let names = VStack(alignment: .leading, spacing: 3) {
            Text(entryTitle(item)).fontWeight(.semibold)
            if let organization = careerValue(item.organization) {
                Text(organization).foregroundStyle(.secondary)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                names.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                entryDates(item).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                names
                entryDates(item)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func entryDates(_ item: CandidateProfileEntry) -> some View {
        Group {
            if let start = item.startDate, let end = item.endDate {
                Text(String(localized: "career.date.range", defaultValue: "\(start.value) – \(end.value)"))
            } else if let start = item.startDate {
                Text(String(localized: "career.date.start", defaultValue: "Start: \(start.value)"))
            } else if let end = item.endDate {
                Text(String(localized: "career.date.end", defaultValue: "End: \(end.value)"))
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func entryDetails(_ item: CandidateProfileEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let description = careerValue(item.description) {
                profileText(description)
            }
            if let attributes = item.attributes {
                ForEach(attributes.keys.sorted(), id: \.self) { key in
                    if let itemValue = attributes[key] {
                        Text(verbatim: "\(key): \(itemValue)")
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }
        }
    }
}
