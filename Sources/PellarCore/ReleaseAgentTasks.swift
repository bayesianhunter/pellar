import Foundation

/// Follow-up work Pellar hands back to the calling agent at a release milestone.
/// Pellar states the facts and never runs git or any follow-up action itself.
///
/// Facts come only from the sealed plan and journal, so every status or reconcile
/// derives the same tasks. The project binding is resolved from the registry at
/// output time and is not sealed.
public struct ReleaseAgentTask: Codable, Equatable, Sendable {
    /// Declared in release order.
    public enum Milestone: String, Codable, CaseIterable, Sendable {
        case buildProcessed = "build_processed"
        case testflightDistributed = "testflight_distributed"
        case submittedForReview = "submitted_for_review"
        case released
    }

    public struct App: Codable, Equatable, Sendable {
        public let id: String
        public let bundleIdentifier: String
    }

    /// Where the repository's own human-readable follow-up rules live,
    /// relative to that repository's root.
    public struct Rules: Codable, Equatable, Sendable {
        public let file: String
        public let section: String?

        public init(file: String, section: String?) {
            self.file = file
            self.section = section
        }

        enum CodingKeys: String, CodingKey { case file, section }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(file, forKey: .file)
            try container.encodeNullable(section, forKey: .section)
        }
    }

    /// The TestFlight run whose build an App Store promotion submits.
    public struct Promotion: Codable, Equatable, Sendable {
        public let predecessorPlanHash: String
        public let predecessorRunID: String
        /// Always true for a promotion; spelled out so a caller never has to infer it.
        public let sameBuild: Bool
    }

    public struct FollowUp: Codable, Equatable, Sendable {
        public let permission: ReleaseFollowUpPolicy.Permission
        /// `project_policy`, `no_project_policy` (the project declares no
        /// follow-up permissions), `project_unresolved` (no registered
        /// project matches the plan's bundle ID exactly once), or
        /// `released_outside_pellar` (a release no Pellar grant or sealed automatic
        /// policy covers), `submitted_outside_pellar` (the owner submitted the
        /// run's review in App Store Connect), each with its own permission, or
        /// `owner_approved` (the owner approved this run's milestone).
        public let reason: String
        /// Whether the project declares a tag policy (`tags plan` computes it).
        public let tagPolicy: Bool
        public var completionPolicy: ReleaseCompletionPolicy? = nil
    }

    public let kind: String
    public let milestone: Milestone
    /// `app-store` or `testflight`, from the sealed plan.
    public let channel: String
    /// Registry project resolved by the plan's bundle ID (or bound by the
    /// command); nil when no registered project matches exactly once.
    public let project: String?
    /// Canonical app repository identity; nil with `project`.
    public let repository: RepositoryIdentity?
    public let rules: Rules?
    public let app: App
    public let marketingVersion: String
    public let build: String
    public let sourceCommit: String
    public let planHash: String
    public let runID: String
    public let promotion: Promotion?
    /// When Pellar recorded the proving event (its own clock), not when Apple acted.
    public let occurredAt: String
    /// Apple's own timestamp for the milestone, when App Store Connect exposes one.
    public let appleTimestamp: String?
    /// `asc_review_submission_submitted_date`, `not_exposed_by_asc` (App
    /// Store Connect has no release date on the version; `occurredAt` is then
    /// the time Pellar observed the released state), or `not_recorded` (the
    /// sealed evidence carries no Apple time for this milestone).
    public let appleTimestampSource: String
    /// `released` only: `pellar_release_grant`, `pellar_automatic_after_approval`,
    /// or `outside_pellar`. Nil for `submitted_for_review`.
    public let releaseAuthority: String?
    public let followUp: FollowUp
    public let stepID: String
    public let eventSequence: Int

    enum CodingKeys: String, CodingKey {
        case kind, milestone, channel, project, repository, rules, app, marketingVersion, build
        case sourceCommit, planHash, runID, promotion, occurredAt, appleTimestamp
        case appleTimestampSource, releaseAuthority, followUp, stepID, eventSequence
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(milestone, forKey: .milestone)
        try container.encode(channel, forKey: .channel)
        try container.encodeNullable(project, forKey: .project)
        try container.encodeNullable(repository, forKey: .repository)
        try container.encodeNullable(rules, forKey: .rules)
        try container.encode(app, forKey: .app)
        try container.encode(marketingVersion, forKey: .marketingVersion)
        try container.encode(build, forKey: .build)
        try container.encode(sourceCommit, forKey: .sourceCommit)
        try container.encode(planHash, forKey: .planHash)
        try container.encode(runID, forKey: .runID)
        try container.encodeNullable(promotion, forKey: .promotion)
        try container.encode(occurredAt, forKey: .occurredAt)
        try container.encodeNullable(appleTimestamp, forKey: .appleTimestamp)
        try container.encode(appleTimestampSource, forKey: .appleTimestampSource)
        try container.encodeNullable(releaseAuthority, forKey: .releaseAuthority)
        try container.encode(followUp, forKey: .followUp)
        try container.encode(stepID, forKey: .stepID)
        try container.encode(eventSequence, forKey: .eventSequence)
    }
}

extension KeyedEncodingContainer {
    mutating func encodeNullable<T: Encodable>(_ value: T?, forKey key: Key) throws {
        if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
    }
}

/// What a project allows the calling agent to do on its own at each
/// milestone. Absent means report-only everywhere. It never widens the
/// caller's own harness permissions, and Pellar's release grants never cover it.
public struct ReleaseFollowUpPolicy: Codable, Equatable, Sendable {
    public enum Permission: String, Codable, Sendable {
        case act
        case reportOnly = "report_only"
    }

    public let rulesSection: String?
    public let buildProcessed: Permission
    public let testflightDistributed: Permission
    public let submittedForReview: Permission
    public let released: Permission
    /// A release Pellar observed without its own release grant or a sealed
    /// automatic-release policy (for example a manual release in the web UI).
    public let releasedOutsidePellar: Permission
    /// A review submission the owner made in App Store Connect for this run.
    public let submittedOutsidePellar: Permission

    public init(
        rulesSection: String? = nil, buildProcessed: Permission = .reportOnly,
        testflightDistributed: Permission = .reportOnly, submittedForReview: Permission = .reportOnly,
        released: Permission = .reportOnly, releasedOutsidePellar: Permission = .reportOnly,
        submittedOutsidePellar: Permission = .reportOnly
    ) {
        self.rulesSection = rulesSection
        self.buildProcessed = buildProcessed
        self.testflightDistributed = testflightDistributed
        self.submittedForReview = submittedForReview
        self.released = released
        self.releasedOutsidePellar = releasedOutsidePellar
        self.submittedOutsidePellar = submittedOutsidePellar
    }

    enum CodingKeys: String, CodingKey {
        case rulesSection, buildProcessed, testflightDistributed, submittedForReview, released, releasedOutsidePellar
        case submittedOutsidePellar
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rulesSection = try values.decodeIfPresent(String.self, forKey: .rulesSection)
        buildProcessed = try values.decodeIfPresent(Permission.self, forKey: .buildProcessed) ?? .reportOnly
        testflightDistributed = try values.decodeIfPresent(Permission.self, forKey: .testflightDistributed) ?? .reportOnly
        submittedForReview = try values.decodeIfPresent(Permission.self, forKey: .submittedForReview) ?? .reportOnly
        released = try values.decodeIfPresent(Permission.self, forKey: .released) ?? .reportOnly
        releasedOutsidePellar = try values.decodeIfPresent(Permission.self, forKey: .releasedOutsidePellar) ?? .reportOnly
        submittedOutsidePellar = try values.decodeIfPresent(Permission.self, forKey: .submittedOutsidePellar) ?? .reportOnly
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(rulesSection, forKey: .rulesSection)
        // Build and TestFlight permissions appear only once a project grants them.
        if buildProcessed != .reportOnly { try values.encode(buildProcessed, forKey: .buildProcessed) }
        if testflightDistributed != .reportOnly { try values.encode(testflightDistributed, forKey: .testflightDistributed) }
        try values.encode(submittedForReview, forKey: .submittedForReview)
        try values.encode(released, forKey: .released)
        try values.encode(releasedOutsidePellar, forKey: .releasedOutsidePellar)
        if submittedOutsidePellar != .reportOnly { try values.encode(submittedOutsidePellar, forKey: .submittedOutsidePellar) }
    }

    public func permission(for milestone: ReleaseAgentTask.Milestone) -> Permission {
        switch milestone {
        case .buildProcessed: buildProcessed
        case .testflightDistributed: testflightDistributed
        case .submittedForReview: submittedForReview
        case .released: released
        }
    }
}

/// The registry project an agent task is resolved against. Contains no
/// local path: everything here may be printed.
public struct ReleaseProjectBinding: Equatable, Sendable {
    public let project: String
    public let repository: RepositoryIdentity
    public let rulesFile: String
    public let followUp: ReleaseFollowUpPolicy?
    public let tagPolicyDeclared: Bool
    public let completion: ReleaseCompletionPolicy?
    /// Milestones the project's effective tag policy declares. Build and
    /// TestFlight milestones are derived only when declared here, so projects
    /// that do not tag them see no extra tasks.
    public let tagMilestones: Set<ReleaseAgentTask.Milestone>

    public init(
        project: String, repository: RepositoryIdentity, rulesFile: String,
        followUp: ReleaseFollowUpPolicy?, tagPolicyDeclared: Bool, completion: ReleaseCompletionPolicy? = nil,
        tagMilestones: Set<ReleaseAgentTask.Milestone> = [.submittedForReview, .released]
    ) {
        self.tagMilestones = tagMilestones
        self.project = project
        self.repository = repository
        self.rulesFile = rulesFile
        self.followUp = followUp
        self.tagPolicyDeclared = tagPolicyDeclared
        self.completion = completion
    }
}

public enum ReleaseAgentTasks {
    /// App Store version states that mean the version is on sale.
    static let releasedStates: Set<String> = ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE"]
    public static let submittedDateSource = "asc_review_submission_submitted_date"
    public static let notExposedByASC = "not_exposed_by_asc"
    public static let notRecorded = "not_recorded"

    /// - `submitted_for_review`: the submit step sealed success, which the
    ///   journal allows only with a `submitted_date` Apple is looking at.
    /// - `released`: the release monitor sealed READY_FOR_DISTRIBUTION, or
    ///   any journal event observed this exact version on sale — including a
    ///   release someone made in App Store Connect outside Pellar, which a
    ///   reconcile records even though no release grant exists to seal it.
    public static func derive(
        plan: ReleasePlan, journal: ReleaseJournal, binding proposedBinding: ReleaseProjectBinding?
    ) -> [ReleaseAgentTask] {
        let binding = proposedBinding.flatMap { $0.repository == plan.source.repository ? $0 : nil }
        func string(_ event: ReleaseJournalEvent, _ key: String) -> String? {
            if case .string(let value)? = event.evidence[key] { value } else { nil }
        }
        func stepID(_ kind: ReleasePlan.StepKind) -> String? {
            plan.steps.first { $0.kind == kind }?.id
        }
        let sealed = journal.events.filter { $0.kind == .stepSucceeded }
        func sealedStep(_ kind: ReleasePlan.StepKind) -> ReleaseJournalEvent? {
            guard let id = stepID(kind) else { return nil }
            return sealed.first { $0.stepID == id }
        }
        func followUp(_ milestone: ReleaseAgentTask.Milestone, authority: String?) -> ReleaseAgentTask.FollowUp {
            guard let binding else {
                return .init(permission: .reportOnly, reason: "project_unresolved", tagPolicy: false)
            }
            guard let policy = binding.followUp else {
                return .init(permission: .reportOnly, reason: "no_project_policy", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            }
            switch (milestone, authority) {
            case (.buildProcessed, _):
                return .init(permission: policy.buildProcessed, reason: "project_policy", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            case (.testflightDistributed, _):
                return .init(permission: policy.testflightDistributed, reason: "project_policy", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            case (.submittedForReview, "outside_pellar"):
                return .init(permission: policy.submittedOutsidePellar, reason: "submitted_outside_pellar", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            case (.submittedForReview, _):
                return .init(permission: policy.submittedForReview, reason: "project_policy", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            case (.released, "outside_pellar"):
                return .init(permission: policy.releasedOutsidePellar, reason: "released_outside_pellar", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            case (.released, _):
                return .init(permission: policy.released, reason: "project_policy", tagPolicy: binding.tagPolicyDeclared, completionPolicy: binding.completion)
            }
        }
        func task(
            _ milestone: ReleaseAgentTask.Milestone, _ event: ReleaseJournalEvent,
            appleTimestamp: String?, authority: String?, origin: String? = nil
        ) -> ReleaseAgentTask {
            .init(
                kind: "release_milestone", milestone: milestone,
                channel: plan.appStore.submission == .submit ? "app-store" : "testflight",
                project: binding?.project, repository: binding?.repository,
                rules: binding.map { .init(file: $0.rulesFile, section: $0.followUp?.rulesSection) },
                app: .init(id: plan.app.id, bundleIdentifier: plan.app.bundleIdentifier),
                marketingVersion: plan.release.marketingVersion, build: plan.release.build,
                sourceCommit: plan.artifact.sourceCommit, planHash: journal.planHash,
                runID: journal.runID,
                promotion: plan.predecessor.map {
                    .init(predecessorPlanHash: $0.planHash, predecessorRunID: $0.runID, sameBuild: true)
                },
                occurredAt: event.occurredAt,
                appleTimestamp: appleTimestamp,
                appleTimestampSource: appleTimestamp != nil ? submittedDateSource
                    : milestone == .released ? notExposedByASC : notRecorded,
                releaseAuthority: authority,
                followUp: followUp(milestone, authority: authority ?? origin),
                stepID: event.stepID ?? "", eventSequence: event.sequence
            )
        }

        var tasks: [ReleaseAgentTask] = []
        let declared = binding?.tagMilestones ?? []
        if declared.contains(.buildProcessed), let processed = sealedStep(.waitForBuildProcessing) {
            tasks.append(task(.buildProcessed, processed, appleTimestamp: nil, authority: nil))
        }
        // The first sealed distribution (internal or external) is when testers can install the build.
        if declared.contains(.testflightDistributed),
           let distributed = sealed.first(where: { event in
               plan.steps.contains { $0.id == event.stepID && $0.kind == .distributeTestFlight }
           }) {
            tasks.append(task(.testflightDistributed, distributed, appleTimestamp: nil, authority: nil))
        }
        // A granted seal of an automatic approval carries no origin, so the journal
        // decides: Pellar sent the submit only if an attempt was accepted or still
        // open when the step sealed. Closure matches `unresolvedAttempt`.
        let submitStep = stepID(.submitAppStoreReview)
        let reviewStep = stepID(.monitorAppStoreReview)
        let resubmissions = journal.events.lazy.filter {
            $0.stepID == reviewStep && ($0.kind == .stepWaiting || $0.kind == .stepSucceeded)
                && $0.evidence["review_resubmission_origin"] == "outside_pellar"
        }
        // The monitor enforces nondecreasing dates. Polls and approval must keep the first observation of that cycle.
        let resubmission = resubmissions.last.map { latest in
            guard let raw = string(latest, "submitted_date"), let instant = GrantWindow.timestamp(raw) else { return latest }
            return resubmissions.first { event in
                guard let date = string(event, "submitted_date") else { return false }
                return date == raw || GrantWindow.timestamp(date) == instant
            } ?? latest
        }
        let submittedOutside = resubmission != nil || (sealedStep(.submitAppStoreReview).map { seal in
            switch string(seal, "review_submission_origin") {
            case "outside_pellar": return true
            case "unattributed": return false
            default:
                let attempts = journal.events.filter { $0.stepID == submitStep && $0.sequence < seal.sequence }
                if attempts.contains(where: { $0.kind == .applyAccepted }) { return false }
                guard let started = attempts.last(where: { $0.kind == .applyStarted }) else { return true }
                return attempts.contains {
                    $0.sequence > started.sequence && $0.kind == .stepWaiting && $0.attemptID == started.attemptID
                }
            }
        } ?? false)
        if let submit = resubmission ?? sealedStep(.submitAppStoreReview) {
            let submittedDate = string(submit, "submitted_date").flatMap {
                $0.isEmpty || $0 == BetaReviewEvidence.submittedDateNotReported ? nil : $0
            }
            tasks.append(task(.submittedForReview, submit, appleTimestamp: submittedDate, authority: nil,
                              origin: submittedOutside ? "outside_pellar" : nil))
        }
        guard let monitor = stepID(.monitorAppStoreRelease) else { return tasks }
        // Observations are trusted only for the version this run sealed.
        let versionID = sealed.lazy.compactMap { string($0, ReleaseEvidenceKey.appStoreVersionID) }.first
        let released = journal.events.first { event in
            if event.kind == .stepSucceeded, event.stepID == monitor { return true }
            guard let versionID, string(event, ReleaseEvidenceKey.appStoreVersionID) == versionID,
                  let state = string(event, "app_version_state")
            else { return false }
            return releasedStates.contains(state)
        }
        if let released {
            let authority: String
            if let request = sealedStep(.requestAppStoreRelease),
               request.evidence["release_request_correlation"] != "already_released" {
                authority = "pellar_release_grant"
            } else if plan.appStore.releasePolicy == .automaticAfterApproval,
                      sealedStep(.submitAppStoreReview) != nil, !submittedOutside {
                authority = "pellar_automatic_after_approval"
            } else {
                authority = "outside_pellar"
            }
            // App Store Connect's AppStoreVersion carries no release date.
            tasks.append(task(.released, released, appleTimestamp: nil, authority: authority))
        }
        return tasks
    }

    /// The owner took these milestones of this run back after making them in
    /// App Store Connect. Nothing is stored: the tag or release is the record.
    /// A project's own report-only choice is never widened.
    static let outsideReasons: Set<String> = ["released_outside_pellar", "submitted_outside_pellar"]

    public static func approvedByOwner(
        _ tasks: [ReleaseAgentTask], milestones: Set<ReleaseAgentTask.Milestone>
    ) -> [ReleaseAgentTask] {
        tasks.map { task in
            guard milestones.contains(task.milestone), task.followUp.permission != .act,
                  outsideReasons.contains(task.followUp.reason) else { return task }
            var follow = ReleaseAgentTask.FollowUp(permission: .act, reason: "owner_approved", tagPolicy: task.followUp.tagPolicy)
            follow.completionPolicy = task.followUp.completionPolicy
            return task.replacingFollowUp(follow)
        }
    }
}

extension ReleaseAgentTask {
    func replacingFollowUp(_ followUp: FollowUp) -> ReleaseAgentTask {
        .init(kind: kind, milestone: milestone, channel: channel, project: project, repository: repository, rules: rules,
              app: app, marketingVersion: marketingVersion, build: build, sourceCommit: sourceCommit, planHash: planHash,
              runID: runID, promotion: promotion, occurredAt: occurredAt, appleTimestamp: appleTimestamp,
              appleTimestampSource: appleTimestampSource, releaseAuthority: releaseAuthority, followUp: followUp,
              stepID: stepID, eventSequence: eventSequence)
    }
}
