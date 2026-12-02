import SwiftUI

struct JobSearchStrategyView: View {
    let snapshot: CareerContextSnapshot?
    let store: ProjectStore
    @State private var preference: Preference = .matching

    private enum Preference: CaseIterable, Identifiable {
        case matching, criteria, autoTriage, communication

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .matching: "career.redesign.jobMatching"
            case .criteria: "career.matching.criteria"
            case .autoTriage: "career.matching.autoTriage"
            case .communication: "career.redesign.communication"
            }
        }

        var icon: String {
            switch self {
            case .matching: "scope"
            case .criteria: "chart.bar"
            case .autoTriage: "line.3.horizontal.decrease.circle"
            case .communication: "bubble.left.and.bubble.right"
            }
        }
    }

    var body: some View {
        CareerContextPage(snapshot: snapshot, store: store, page: .jobSearchStrategy) { snapshot in
            strategyPage(snapshot)
        }
    }

    private func strategyPage(_ snapshot: CareerContextSnapshot) -> some View {
        VStack(spacing: 0) {
            careerTextTabs(Preference.allCases, selection: $preference, title: \.title)
            Divider()

            careerReadingPane(snapshot) { width in
                Label(preference.title, systemImage: preference.icon)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                switch preference {
                case .matching: jobMatching(snapshot.policy, width: width)
                case .criteria: ratingCriteria(snapshot.policy)
                case .autoTriage: autoTriage(snapshot.policy.autoTriage)
                case .communication: communicationSection(snapshot.communicationPolicy)
                }
            }
            .id(preference)
        }
    }

    private func settingsGroup<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func tags(_ items: [String]) -> some View {
        if items.isEmpty {
            Text("career.redesign.policy.notConfigured").foregroundStyle(.secondary)
        } else {
            CareerSkillWrap {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Text(verbatim: item)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func jobMatching(_ policy: MatchingPolicy, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup("career.visual.targets") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("career.matching.locations").font(.subheadline.weight(.semibold))
                    tags(policy.targetLocations)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("career.matching.roles").font(.subheadline.weight(.semibold))
                    tags(policy.targetRoles)
                }
                Divider()
                LabeledContent("career.matching.salary") {
                    Text(careerValue(policy.salaryExpectation) ?? String(localized: "career.redesign.policy.notConfigured"))
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            let columns = width >= 620
                ? [GridItem(.flexible(), spacing: 16, alignment: .topLeading),
                   GridItem(.flexible(), alignment: .topLeading)]
                : [GridItem(.flexible(), alignment: .topLeading)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                settingsGroup("career.matching.constraints") { valueRows(policy.hardConstraints) }
                settingsGroup("career.matching.preferences") { valueRows(policy.preferences) }
            }
        }
    }

    private func ratingCriteria(_ policy: MatchingPolicy) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup("career.visual.scoringDimensions") {
                if policy.ratingCriteria.isEmpty {
                    Text("career.redesign.policy.notConfigured").foregroundStyle(.secondary)
                }
                ForEach(Array(policy.ratingCriteria.enumerated()), id: \.element.id) { index, criterion in
                    if index > 0 { Divider() }
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(criterion.title).font(.subheadline.weight(.semibold))
                            if let weight = criterion.weight {
                                LabeledContent("career.matching.weight") { Text(weight, format: .number) }
                            }
                            if let description = careerValue(criterion.description) {
                                Text(description).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        CareerMetadataButton {
                            careerMetadataField("career.metadata.id", criterion.id)
                            careerSourceRows(criterion.source)
                        }
                    }
                }
            }
            settingsGroup("career.redesign.ratingVersion") {
                Text("career.redesign.ratingVersion.perAssessment").foregroundStyle(.secondary)
            }
        }
    }

    private func autoTriage(_ policy: MatchingPolicy.AutoTriage) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup("career.visual.settings") {
                LabeledContent("career.matching.status") {
                    Text(policy.enabled ? LocalizedStringKey("career.enabled") : LocalizedStringKey("career.disabled"))
                }
                Divider()
                LabeledContent("career.matching.threshold") {
                    Text(policy.dismissBelowScore, format: .number)
                }
            }
            settingsGroup("career.visual.rules") {
                Text("career.redesign.autoTriage.rule")
                Text("career.redesign.autoTriage.noAutoApply")
            }
        }
    }

    private func communicationSection(_ policy: CommunicationPolicy) -> some View {
        let outreach = policy.scenarios.initialOutreach
        return VStack(alignment: .leading, spacing: 16) {
            settingsGroup("career.visual.communicationGeneral") {
                values("career.communication.objective", [communicationLabel(policy.general.objective)])
                Divider()
                values("career.communication.generalGuidelines", policy.general.guidelines)
                Divider()
                values("career.communication.constraints", policy.general.constraints.map(communicationLabel))
            }
            settingsGroup("career.communication.outreach") {
                LabeledContent("career.communication.style") {
                    Text(communicationLabel(outreach.style)).textSelection(.enabled)
                }
                Divider()
                LabeledContent("career.communication.projectNames") {
                    Text(outreach.mentionPersonalProjectNames ? LocalizedStringKey("career.yes") : LocalizedStringKey("career.no"))
                }
                Divider()
                values("career.communication.outreachGuidelines", outreach.guidelines)
            }
            settingsGroup("career.communication.channels") {
                if policy.channelOverrides.isEmpty {
                    Text("career.redesign.policy.notConfigured").foregroundStyle(.secondary)
                }
                ForEach(Array(policy.channelOverrides.keys.sorted().enumerated()), id: \.element) { index, channel in
                    if let override = policy.channelOverrides[channel]?.initialOutreach {
                        if index > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(channel == "boss" ? "BOSS" : channel).fontWeight(.semibold)
                            LabeledContent("career.communication.maxChars") { Text(override.maxChars, format: .number) }
                            LabeledContent("career.communication.salutation") {
                                Text(override.defaultSalutation).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    private func communicationLabel(_ value: String) -> String {
        switch value {
        case "communicate_relevant_capabilities": String(localized: "career.communication.objective.relevantCapabilities")
        case "concise_practical": String(localized: "career.communication.style.concisePractical")
        case "no_fabricated_experience": String(localized: "career.communication.constraint.noFabrication")
        case "no_exaggerated_claims": String(localized: "career.communication.constraint.noExaggeration")
        case "no_unverified_outcomes": String(localized: "career.communication.constraint.noUnverifiedOutcomes")
        default: value
        }
    }

    private func values(_ title: LocalizedStringKey, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            valueRows(items)
        }
    }

    @ViewBuilder
    private func valueRows(_ items: [String]) -> some View {
        if items.isEmpty {
            Text("career.redesign.policy.notConfigured").foregroundStyle(.secondary)
        } else {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(verbatim: item)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}
