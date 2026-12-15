import Foundation

/// A project's declarative release-tag policy. Pellar computes the exact tag
/// name, target and message for each reached milestone and the git commands
/// that would create and push it; the calling agent decides whether to run
/// them. Pellar itself only reads git.
public struct ReleaseTagPolicy: Codable, Equatable, Sendable {
    /// The fallback for a registered project with no `tags` declaration.
    /// Availability of a policy never grants follow-up execution permission.
    public static let defaultPolicy = preset(.releaseCandidate)

    /// Which release events receive a tag. Derived from the declared
    /// templates, so a hand-written policy is classified the same way as a preset.
    public enum Scheme: String, Codable, CaseIterable, Sendable {
        case releaseCandidate = "release_candidate"
        case finalOnly = "final_only"
        case prereleaseChain = "prerelease_chain"
        case everyBuild = "every_build"
        case custom

        public static let presets: [Scheme] = [.releaseCandidate, .finalOnly, .prereleaseChain, .everyBuild]

        var milestones: Set<ReleaseAgentTask.Milestone> {
            switch self {
            case .releaseCandidate: [.submittedForReview, .released]
            case .finalOnly: [.released]
            case .prereleaseChain: [.testflightDistributed, .submittedForReview, .released]
            case .everyBuild: [.buildProcessed, .submittedForReview, .released]
            case .custom: []
            }
        }
    }

    /// Naming conventions a preset can follow so an adopted scheme keeps the
    /// repository's existing tag spelling.
    public struct Naming: Codable, Equatable, Sendable {
        /// Version prefix, `v` or empty.
        public let prefix: String
        /// Between a pre-release label and its counter: `.` (`rc.1`) or empty (`rc1`).
        public let counterSeparator: String

        public static let standard = Naming(prefix: "v", counterSeparator: ".")

        public init(prefix: String, counterSeparator: String) {
            self.prefix = prefix
            self.counterSeparator = counterSeparator
        }

        var isValid: Bool { ["v", ""].contains(prefix) && [".", ""].contains(counterSeparator) }
    }

    public static func preset(_ scheme: Scheme, naming: Naming = .standard) -> ReleaseTagPolicy {
        let version = naming.prefix + "{marketingVersion}"
        func lines(_ title: String) -> [String] {
            ["{tagName}", "", title, "Observed {occurredAt}", "source {sourceCommit}", "plan hash {planHash}", "run {runID}"]
        }
        let milestones = scheme.milestones
        return ReleaseTagPolicy(
            buildProcessed: milestones.contains(.buildProcessed)
                ? .init(name: "builds/{marketingVersion}/{build}", message: lines("Build {marketingVersion} ({build})")) : nil,
            testflightDistributed: milestones.contains(.testflightDistributed)
                ? .init(name: version + "-beta" + naming.counterSeparator + "{n}", message: lines("TestFlight {marketingVersion} ({build})")) : nil,
            submittedForReview: milestones.contains(.submittedForReview)
                ? .init(name: version + "-rc" + naming.counterSeparator + "{n}", message: lines("Release candidate {marketingVersion} ({build})")) : nil,
            released: milestones.contains(.released)
                ? .init(name: version, message: lines("Released {marketingVersion} ({build})")) : nil)
    }

    public struct Template: Codable, Equatable, Sendable {
        /// Tag name; may use `{marketingVersion}`, `{build}` and, for counter
        /// milestones only, `{n}` (the per-version counter).
        public let name: String
        /// Message lines joined with `\n`. A line whose placeholder has no
        /// value is dropped; `{if:<fact>}` renders empty when the fact holds
        /// and drops the line otherwise.
        public let message: [String]

        public init(name: String, message: [String]) {
            self.name = name
            self.message = message
        }
    }

    public let remote: String
    public let baseBranch: String
    /// Remote branch patterns (one `*` at most) whose commits may also be
    /// tagged, for release and hotfix branches that are not yet on the base.
    public let releaseBranches: [String]
    /// IANA zone used to render `{date}`.
    public let timeZone: String
    /// Locale whose sealed `whatsNew` renders as `{releaseNotes}`.
    public let releaseNotesLocale: String?
    /// When each milestone a scheme change added started being tagged, by
    /// policy key. Earlier observations of that milestone get no new tag, so a
    /// change never back-fills old runs; milestones tagged all along have no entry.
    public let adoptedAt: [String: String]
    /// Earlier preset spellings may identify existing tags after an explicit naming change.
    public let previousNames: [String: [String]]
    public let buildProcessed: Template?
    public let testflightDistributed: Template?
    public let submittedForReview: Template?
    public let released: Template?

    enum CodingKeys: String, CodingKey {
        case remote, baseBranch, releaseBranches, timeZone, releaseNotesLocale, adoptedAt, previousNames
        case buildProcessed, testflightDistributed, submittedForReview, released
    }

    public init(
        remote: String = "origin", baseBranch: String = "main", releaseBranches: [String] = [],
        timeZone: String = "UTC", releaseNotesLocale: String? = nil, adoptedAt: [String: String] = [:],
        previousNames: [String: [String]] = [:],
        buildProcessed: Template? = nil, testflightDistributed: Template? = nil,
        submittedForReview: Template?, released: Template?
    ) {
        self.remote = remote
        self.baseBranch = baseBranch
        self.releaseBranches = releaseBranches
        self.timeZone = timeZone
        self.releaseNotesLocale = releaseNotesLocale
        self.adoptedAt = adoptedAt
        self.previousNames = previousNames
        self.buildProcessed = buildProcessed
        self.testflightDistributed = testflightDistributed
        self.submittedForReview = submittedForReview
        self.released = released
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        remote = try values.decodeIfPresent(String.self, forKey: .remote) ?? "origin"
        baseBranch = try values.decodeIfPresent(String.self, forKey: .baseBranch) ?? "main"
        releaseBranches = try values.decodeIfPresent([String].self, forKey: .releaseBranches) ?? []
        timeZone = try values.decodeIfPresent(String.self, forKey: .timeZone) ?? "UTC"
        releaseNotesLocale = try values.decodeIfPresent(String.self, forKey: .releaseNotesLocale)
        adoptedAt = try values.decodeIfPresent([String: String].self, forKey: .adoptedAt) ?? [:]
        previousNames = try values.decodeIfPresent([String: [String]].self, forKey: .previousNames) ?? [:]
        buildProcessed = try values.decodeIfPresent(Template.self, forKey: .buildProcessed)
        testflightDistributed = try values.decodeIfPresent(Template.self, forKey: .testflightDistributed)
        submittedForReview = try values.decodeIfPresent(Template.self, forKey: .submittedForReview)
        released = try values.decodeIfPresent(Template.self, forKey: .released)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(remote, forKey: .remote)
        try values.encode(baseBranch, forKey: .baseBranch)
        if !releaseBranches.isEmpty { try values.encode(releaseBranches, forKey: .releaseBranches) }
        try values.encode(timeZone, forKey: .timeZone)
        try values.encodeIfPresent(releaseNotesLocale, forKey: .releaseNotesLocale)
        if !adoptedAt.isEmpty { try values.encode(adoptedAt, forKey: .adoptedAt) }
        if !previousNames.isEmpty { try values.encode(previousNames, forKey: .previousNames) }
        try values.encodeIfPresent(buildProcessed, forKey: .buildProcessed)
        try values.encodeIfPresent(testflightDistributed, forKey: .testflightDistributed)
        try values.encodeIfPresent(submittedForReview, forKey: .submittedForReview)
        try values.encodeIfPresent(released, forKey: .released)
    }

    public func template(for milestone: ReleaseAgentTask.Milestone) -> Template? {
        switch milestone {
        case .buildProcessed: buildProcessed
        case .testflightDistributed: testflightDistributed
        case .submittedForReview: submittedForReview
        case .released: released
        }
    }

    /// Milestones this policy tags, in release order.
    public var declaredMilestones: [ReleaseAgentTask.Milestone] {
        ReleaseAgentTask.Milestone.allCases.filter { template(for: $0) != nil }
    }

    public var scheme: Scheme {
        let declared = Set(declaredMilestones)
        return Scheme.presets.first { $0.milestones == declared } ?? .custom
    }

    /// Only milestones absent from the old scheme receive an adoption time.
    public func adopting(_ scheme: Scheme, naming: Naming, releaseBranches: [String]? = nil, at now: String,
                         useNamingForExisting: Bool = false) -> ReleaseTagPolicy {
        let fresh = Self.preset(scheme, naming: naming)
        var adopted: [String: String] = [:]
        var templates: [ReleaseAgentTask.Milestone: Template] = [:]
        var prior: [String: [String]] = [:]
        for milestone in fresh.declaredMilestones {
            guard let new = fresh.template(for: milestone) else { continue }
            let key = milestone.policyKey
            guard let old = template(for: milestone) else {
                adopted[key] = now
                templates[milestone] = new
                continue
            }
            adopted[key] = adoptedAt[key]
            let rename = useNamingForExisting && old.name != new.name && Self.presetNames(for: milestone).contains(old.name)
            let selected = rename ? Template(name: new.name, message: old.message) : old
            templates[milestone] = selected
            let previous = Set(previousNames[key, default: []] + (rename ? [old.name] : []))
                .subtracting([selected.name])
            if !previous.isEmpty { prior[key] = previous.sorted() }
        }
        return ReleaseTagPolicy(
            remote: remote, baseBranch: baseBranch, releaseBranches: releaseBranches ?? self.releaseBranches,
            timeZone: timeZone, releaseNotesLocale: releaseNotesLocale, adoptedAt: adopted, previousNames: prior,
            buildProcessed: templates[.buildProcessed], testflightDistributed: templates[.testflightDistributed],
            submittedForReview: templates[.submittedForReview], released: templates[.released])
    }

    public var presetNaming: Naming {
        let samples = declaredMilestones.compactMap { template(for: $0)?.name }.map { name in
            Self.replacingTokens(in: name) { $0 == "marketingVersion" ? "1.2.3" : "1" }
        }
        return ReleaseTagSchemeDetector.detect(tagNames: samples).naming
    }

    func names(for milestone: ReleaseAgentTask.Milestone) -> [String] {
        guard let primary = template(for: milestone)?.name else { return [] }
        return [primary] + previousNames[milestone.policyKey, default: []]
    }

    private static func presetNames(for milestone: ReleaseAgentTask.Milestone) -> Set<String> {
        let scheme: Scheme = milestone == .buildProcessed ? .everyBuild : .prereleaseChain
        return Set(["v", ""].flatMap { prefix in
            [".", ""].compactMap { separator in
                preset(scheme, naming: .init(prefix: prefix, counterSeparator: separator)).template(for: milestone)?.name
            }
        })
    }

    static func usesCounter(_ milestone: ReleaseAgentTask.Milestone) -> Bool {
        milestone == .testflightDistributed || milestone == .submittedForReview
    }

    static let nameTokens: Set<String> = ["marketingVersion", "build", "n"]
    static let messageTokens: Set<String> = [
        "tagName", "marketingVersion", "build", "n", "runID", "planHash", "predecessorPlanHash",
        "predecessorRunID", "date", "appleTimestamp", "occurredAt", "sourceCommit", "releaseNotes",
        "rcTagName", "if:promotion", "if:sameBuildAsPredecessor",
    ]
    static var refSafe: Regex<Substring> { #/[A-Za-z0-9._\/+-]+/# }

    public static func branchPatternIssue(_ pattern: String) -> Bool {
        (try? #/[A-Za-z0-9._\/*-]+/#.wholeMatch(in: pattern)) == nil || pattern.contains("..")
            || pattern.contains("//") || pattern.hasPrefix("-") || pattern.hasPrefix("/") || pattern.hasSuffix("/")
            || pattern.filter({ $0 == "*" }).count > 1 || pattern.hasSuffix(".lock")
    }

    public var issues: [String] {
        var issues: [String] = []
        if (try? #/[A-Za-z0-9._-]+/#.wholeMatch(in: remote)) == nil || remote.hasPrefix("-") {
            issues.append("tags.remote must be a plain remote name")
        }
        if (try? Self.refSafe.wholeMatch(in: baseBranch)) == nil || baseBranch.contains("..") || baseBranch.hasPrefix("-")
            || baseBranch.contains("+")
        {
            issues.append("tags.baseBranch must be a plain branch name")
        }
        if releaseBranches.contains(where: Self.branchPatternIssue) || Set(releaseBranches).count != releaseBranches.count
            || releaseBranches.contains(baseBranch)
        {
            issues.append("tags.releaseBranches must be distinct branch names or patterns with at most one *, other than baseBranch")
        }
        if TimeZone(identifier: timeZone) == nil { issues.append("tags.timeZone must be an IANA time zone") }
        let declaredKeys = Set(declaredMilestones.map(\.policyKey))
        if !Set(adoptedAt.keys).isSubset(of: declaredKeys) || adoptedAt.values.contains(where: { ReleaseTagPlanner.instant($0) == nil }) {
            issues.append("tags.adoptedAt must map declared milestones to ISO 8601 timestamps")
        }
        if !Set(previousNames.keys).isSubset(of: declaredKeys) || declaredMilestones.contains(where: { milestone in
            let names = previousNames[milestone.policyKey, default: []]
            guard let current = template(for: milestone)?.name else { return false }
            let presets = Self.presetNames(for: milestone)
            return !names.isEmpty && (!presets.contains(current) || names.contains(current)
                || Set(names).count != names.count || !Set(names).isSubset(of: presets))
        }) {
            issues.append("tags.previousNames must contain distinct prior preset names of declared milestones")
        }
        if declaredMilestones.isEmpty {
            issues.append("tags must declare at least one of buildProcessed, testflightDistributed, submittedForReview and released")
        }
        for milestone in declaredMilestones {
            guard let template = template(for: milestone) else { continue }
            let label = milestone.policyKey
            let counter = Self.usesCounter(milestone)
            let tokens = Self.tokens(in: template.name)
            var valid = Set(tokens).isSubset(of: Self.nameTokens) && tokens.contains("n") == counter
                && tokens.filter({ $0 == "n" }).count <= 1 && tokens.contains("marketingVersion")
            if milestone == .buildProcessed { valid = valid && tokens.contains("build") }
            if !valid {
                let rule = milestone == .buildProcessed ? " and {build}, without {n}" : counter ? " and exactly one {n}" : " and no {n}"
                issues.append("tags.\(label).name must use {marketingVersion}\(rule)")
            }
            let literal = Self.replacingTokens(in: template.name) { _ in "x" }
            if (try? Self.refSafe.wholeMatch(in: literal)) == nil || literal.contains("..")
                || literal.hasPrefix("-") || literal.hasSuffix(".lock") || literal.hasSuffix("/")
            {
                issues.append("tags.\(label).name is not a safe tag name")
            }
            let unknown = Set(template.message.flatMap(Self.tokens)).subtracting(Self.messageTokens)
            if !unknown.isEmpty { issues.append("tags.\(label).message uses unknown placeholders \(unknown.sorted())") }
            if template.message.isEmpty { issues.append("tags.\(label).message must not be empty") }
        }
        if issues.isEmpty {
            let patterns = declaredMilestones.map { names(for: $0).map(ReleaseTagNamePattern.init) }
            if patterns.indices.contains(where: { first in
                patterns.dropFirst(first + 1).contains { other in
                    patterns[first].contains { pattern in other.contains { pattern.overlaps($0) } }
                }
            }) {
                issues.append("tags templates must produce names no other declared template can match")
            }
        }
        return issues
    }

    static func tokens(in text: String) -> [String] {
        text.matches(of: #/\{([A-Za-z:]+)\}/#).map { String($0.output.1) }
    }

    static func replacingTokens(in text: String, _ value: (String) -> String) -> String {
        text.replacing(#/\{([A-Za-z:]+)\}/#) { value(String($0.output.1)) }
    }
}

private struct ReleaseTagNamePattern {
    private struct Transition {
        let bytes: ClosedRange<UInt8>?
        let target: Int
    }

    private struct Pair: Hashable {
        let left: Int
        let right: Int
    }

    private var states: [[Transition]] = [[]]

    init(_ template: String) {
        let digits: ClosedRange<UInt8> = 48...57
        var current = 0
        var remainder = Substring(template)
        while let match = remainder.firstMatch(of: #/\{([A-Za-z:]+)\}/#) {
            for byte in remainder[..<match.range.lowerBound].utf8 {
                current = append(from: current, matching: byte...byte)
            }
            switch match.output.1 {
            case "marketingVersion":
                var component = appendDigits(from: current, first: digits)
                let end = states.count
                states.append([])
                states[component].append(Transition(bytes: nil, target: end))
                for _ in 0..<2 {
                    let dot = append(from: component, matching: 46...46)
                    component = appendDigits(from: dot, first: digits)
                    states[component].append(Transition(bytes: nil, target: end))
                }
                current = end
            case "build":
                // Plan validation accepts any positive Int spelling, including a leading + and zeros.
                let plus = append(from: current, matching: 43...43)
                states[current].append(Transition(bytes: nil, target: plus))
                states[plus].append(Transition(bytes: 48...48, target: plus))
                current = appendDigits(from: plus, first: 49...57)
            default:
                current = appendDigits(from: current, first: 49...57)
            }
            remainder = remainder[match.range.upperBound...]
        }
        for byte in remainder.utf8 {
            current = append(from: current, matching: byte...byte)
        }
        _ = append(from: current, matching: nil)
    }

    private mutating func append(from state: Int, matching bytes: ClosedRange<UInt8>?) -> Int {
        let target = states.count
        states.append([])
        states[state].append(Transition(bytes: bytes, target: target))
        return target
    }

    private mutating func appendDigits(from state: Int, first: ClosedRange<UInt8>) -> Int {
        let target = append(from: state, matching: first)
        states[target].append(Transition(bytes: 48...57, target: target))
        return target
    }

    // Traverse both patterns together, consuming only bytes both can accept.
    func overlaps(_ other: Self) -> Bool {
        var pending = [Pair(left: 0, right: 0)]
        var visited = Set<Pair>()
        while let pair = pending.popLast() {
            guard visited.insert(pair).inserted else { continue }
            if pair.left == states.count - 1 && pair.right == other.states.count - 1 { return true }
            let right = other.states[pair.right]
            for transition in right where transition.bytes == nil {
                pending.append(Pair(left: pair.left, right: transition.target))
            }
            for transition in states[pair.left] {
                guard let bytes = transition.bytes else {
                    pending.append(Pair(left: transition.target, right: pair.right))
                    continue
                }
                for candidate in right where candidate.bytes?.overlaps(bytes) == true {
                    pending.append(Pair(left: transition.target, right: candidate.target))
                }
            }
        }
        return false
    }
}

extension ReleaseAgentTask.Milestone {
    /// The milestone's key in `tags` and `followUp`.
    public var policyKey: String {
        switch self {
        case .buildProcessed: "buildProcessed"
        case .testflightDistributed: "testflightDistributed"
        case .submittedForReview: "submittedForReview"
        case .released: "released"
        }
    }
}

/// Recognises which scheme a repository already follows from its tag names,
/// so adopting Pellar keeps the existing convention. Recent versions decide;
/// a convention abandoned in older versions does not.
public enum ReleaseTagSchemeDetector {
    public struct Detection: Codable, Equatable, Sendable {
        public let scheme: ReleaseTagPolicy.Scheme?
        public let naming: ReleaseTagPolicy.Naming
        /// Marketing versions examined, newest first, with the kinds found.
        public let evidence: [Version]

        public struct Version: Codable, Equatable, Sendable {
            public let marketingVersion: String
            public let kinds: [String]
        }
    }


    public static func detect(tagNames: [String], examined: Int = 3) -> Detection {
        var kinds: [String: Set<String>] = [:]
        var prefixes: [String: String] = [:]
        var separators: [String: String] = [:]
        for name in tagNames {
            if let build = try? #/builds?/v?([0-9]+(?:\.[0-9]+){0,3})/[0-9]+/#.wholeMatch(in: name) {
                kinds[String(build.output.1), default: []].insert("build")
                continue
            }
            if let build = try? #/v?([0-9]+(?:\.[0-9]+){0,3})\+[0-9]+/#.wholeMatch(in: name) {
                kinds[String(build.output.1), default: []].insert("build")
                continue
            }
            guard let match = try? #/(v?)([0-9]+(?:\.[0-9]+){0,3})(?:-(beta|rc)(\.?)([0-9]+))?/#.wholeMatch(in: name) else { continue }
            let version = String(match.output.2)
            kinds[version, default: []].insert(match.output.3.map(String.init) ?? "final")
            if prefixes[version] == nil || match.output.3 == nil { prefixes[version] = String(match.output.1) }
            if let separator = match.output.4 { separators[version] = String(separator) }
        }
        let ordered = kinds.keys.sorted { compare($0, $1) == .orderedDescending }
        // Versions that shipped describe the convention; unfinished ones only
        // add what they have reached so far.
        let shipped = ordered.filter { kinds[$0]!.contains("final") }
        let window = Array((shipped.isEmpty ? ordered : shipped).prefix(examined))
        let evidence = window.map { Detection.Version(marketingVersion: $0, kinds: kinds[$0]!.sorted()) }
        guard let newest = window.first else { return .init(scheme: nil, naming: .standard, evidence: []) }
        let found = kinds[newest]!
        let scheme: ReleaseTagPolicy.Scheme =
            found.contains("build") ? .everyBuild
            : found.contains("beta") ? .prereleaseChain
            : found.contains("rc") ? .releaseCandidate
            : found == ["final"] ? .finalOnly : .custom
        let naming = ReleaseTagPolicy.Naming(
            prefix: prefixes[newest] ?? window.lazy.compactMap { prefixes[$0] }.first ?? "v",
            counterSeparator: separators[newest] ?? window.lazy.compactMap { separators[$0] }.first ?? ".")
        return .init(scheme: scheme, naming: naming, evidence: evidence)
    }

    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let l = lhs.split(separator: ".").map { Int($0) ?? 0 }, r = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(l.count, r.count) {
            let a = index < l.count ? l[index] : 0, b = index < r.count ? r[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

/// The facts one milestone tag is computed from: the agent task plus the
/// sealed release notes.
public struct ReleaseTagSubject: Equatable, Sendable {
    public let milestone: ReleaseAgentTask.Milestone
    public let marketingVersion: String
    public let build: String
    public let sourceCommit: String
    public let planHash: String
    public let runID: String
    public let predecessorPlanHash: String?
    public let predecessorRunID: String?
    public let appleTimestamp: String?
    public let occurredAt: String
    public let releaseNotes: String?
    public let permission: ReleaseFollowUpPolicy.Permission

    public init(
        milestone: ReleaseAgentTask.Milestone, marketingVersion: String, build: String,
        sourceCommit: String, planHash: String, runID: String, predecessorPlanHash: String?,
        predecessorRunID: String?, appleTimestamp: String?, occurredAt: String,
        releaseNotes: String?, permission: ReleaseFollowUpPolicy.Permission
    ) {
        self.milestone = milestone
        self.marketingVersion = marketingVersion
        self.build = build
        self.sourceCommit = sourceCommit
        self.planHash = planHash
        self.runID = runID
        self.predecessorPlanHash = predecessorPlanHash
        self.predecessorRunID = predecessorRunID
        self.appleTimestamp = appleTimestamp
        self.occurredAt = occurredAt
        self.releaseNotes = releaseNotes
        self.permission = permission
    }

    public init(task: ReleaseAgentTask, plan: ReleasePlan, policy: ReleaseTagPolicy) {
        self.init(
            milestone: task.milestone, marketingVersion: task.marketingVersion, build: task.build,
            sourceCommit: task.sourceCommit, planHash: task.planHash, runID: task.runID,
            predecessorPlanHash: task.promotion?.predecessorPlanHash,
            predecessorRunID: task.promotion?.predecessorRunID,
            appleTimestamp: task.appleTimestamp, occurredAt: task.occurredAt,
            releaseNotes: policy.releaseNotesLocale.flatMap { locale in
                plan.appStore.localizations.first { $0.locale == locale }?.whatsNew
            },
            permission: task.followUp.permission)
    }
}

/// Read-only observations of the app repository, gathered with
/// `for-each-ref`, `cat-file`, `rev-parse`, `merge-base --is-ancestor` and
/// `ls-remote` only.
public struct ReleaseTagRepositoryFacts: Equatable, Sendable {
    public struct LocalTag: Equatable, Sendable {
        public let name: String
        /// The tag object (annotated) or commit (lightweight) the ref names.
        public let objectID: String
        /// The commit it peels to.
        public let target: String
        public let message: String

        public init(name: String, objectID: String, target: String, message: String) {
            self.name = name
            self.objectID = objectID
            self.target = target
            self.message = message
        }
    }

    public struct RemoteTag: Equatable, Sendable {
        public let name: String
        public let objectID: String
        public let target: String

        public init(name: String, objectID: String, target: String) {
            self.name = name
            self.objectID = objectID
            self.target = target
        }
    }

    public let localTags: [LocalTag]
    /// Nil when the remote could not be listed.
    public let remoteTags: [RemoteTag]?
    public let commitPresent: Bool
    /// `refs/remotes/<remote>/<base>` locally, and the remote's own head.
    public let localBaseHead: String?
    public let remoteBaseHead: String?
    /// Nil when it could not be decided (commit or base ref missing).
    public let commitOnBase: Bool?
    /// Remote branches matching the policy's `releaseBranches`, sorted by name.
    public let releaseBranches: [Branch]

    /// One remote release branch: the remote head, the local
    /// `refs/remotes/<remote>/<name>`, and whether that local ref contains the commit.
    public struct Branch: Equatable, Sendable {
        public let name: String
        public let localHead: String?
        public let remoteHead: String
        public let containsCommit: Bool?

        public init(name: String, localHead: String?, remoteHead: String, containsCommit: Bool?) {
            self.name = name
            self.localHead = localHead
            self.remoteHead = remoteHead
            self.containsCommit = containsCommit
        }
    }

    public init(
        localTags: [LocalTag], remoteTags: [RemoteTag]?, commitPresent: Bool,
        localBaseHead: String?, remoteBaseHead: String?, commitOnBase: Bool?, releaseBranches: [Branch] = []
    ) {
        self.localTags = localTags
        self.remoteTags = remoteTags
        self.commitPresent = commitPresent
        self.localBaseHead = localBaseHead
        self.remoteBaseHead = remoteBaseHead
        self.commitOnBase = commitOnBase
        self.releaseBranches = releaseBranches
    }
}

public struct ReleaseTagMilestonePlan: Encodable, Equatable, Sendable {
    public enum Status: String, Encodable, Sendable {
        /// Tag exists locally and on the remote with the right target.
        case done
        /// Nothing exists yet; `commands` create and push it.
        case ready
        /// The tag exists locally with the right target but not on the remote.
        case pushPending = "push_pending"
        /// Local refs are behind the remote; fetch and compute again.
        case needsFetch = "needs_fetch"
        /// A conflict needs a human; nothing may be moved, deleted or forced.
        case blocked
        /// The tag is computed, but project policy does not let the caller act.
        case reportOnly = "report_only"
        /// The policy declares no tag for this milestone.
        case notDeclared = "not_declared"
    }

    public struct Finding: Encodable, Equatable, Sendable {
        public let code: String
        public let detail: String
    }

    public let milestone: ReleaseAgentTask.Milestone
    public let status: Status
    public let tagName: String?
    public let target: String
    public let message: String?
    /// How an existing tag was recognised: `run_id`,
    /// `final_tag_exists` or `name`.
    public let matchedBy: String?
    /// `verified`, `missing`, `differs` or `unchecked`.
    public let remote: String
    public let findings: [Finding]
    /// Exact argv for the caller, in order. Empty unless there is something
    /// the caller may do.
    public let commands: [[String]]

    public var verifiedTagName: String? {
        guard status == .done, remote == "verified", matchedBy != "final_tag_exists" else { return nil }
        return tagName
    }

    /// `commands` as POSIX shell lines, each argument quoted. Callers run
    /// these verbatim or run `commands` without a shell — never their own
    /// re-quoting: the tag message carries free text such as release notes.
    public var shellCommands: [String] {
        commands.map { $0.map(Self.shellQuoted).joined(separator: " ") }
    }

    static func shellQuoted(_ argument: String) -> String {
        if !argument.isEmpty, argument.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_./:@%+=,-".contains($0)) }) {
            return argument
        }
        return "'" + argument.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    enum CodingKeys: String, CodingKey {
        case milestone, status, tagName, target, message, matchedBy, remote, findings, commands, shellCommands
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(milestone, forKey: .milestone)
        try container.encode(status, forKey: .status)
        try container.encodeNullable(tagName, forKey: .tagName)
        try container.encode(target, forKey: .target)
        try container.encodeNullable(message, forKey: .message)
        try container.encodeNullable(matchedBy, forKey: .matchedBy)
        try container.encode(remote, forKey: .remote)
        try container.encode(findings, forKey: .findings)
        try container.encode(commands, forKey: .commands)
        try container.encode(shellCommands, forKey: .shellCommands)
    }
}

public enum ReleaseTagPlanner {
    public static let observedBeforeAdoption = "observed_before_scheme_adoption"

    /// Glob patterns (for `for-each-ref refs/tags/<glob>`) covering every tag
    /// the policy could name for this version.
    public static func tagGlobs(policy: ReleaseTagPolicy, marketingVersion: String, build: String) -> [String] {
        policy.declaredMilestones.flatMap { policy.names(for: $0) }.map { name in
            ReleaseTagPolicy.replacingTokens(in: name) { token in
                switch token {
                case "marketingVersion": marketingVersion
                case "build": build
                default: "*"
                }
            }
        }
    }

    /// Deterministic: the same subjects, policy and facts always give the
    /// same plans. Subjects are handled in milestone order so the release tag
    /// can name the review-candidate tag of the same run.
    public static func plan(
        subjects: [ReleaseTagSubject], policy: ReleaseTagPolicy, facts: ReleaseTagRepositoryFacts
    ) -> [ReleaseTagMilestonePlan] {
        let order = ReleaseAgentTask.Milestone.allCases
        var rcTagName: String?
        var plans: [ReleaseTagMilestonePlan] = []
        for subject in subjects.sorted(by: { order.firstIndex(of: $0.milestone)! < order.firstIndex(of: $1.milestone)! }) {
            let result: ReleaseTagMilestonePlan
            if let since = policy.adoptedAt[subject.milestone.policyKey], let adopted = instant(since),
               let observed = instant(subject.occurredAt), observed < adopted {
                result = .init(milestone: subject.milestone, status: .notDeclared, tagName: nil,
                               target: subject.sourceCommit, message: nil, matchedBy: nil, remote: "unchecked",
                               findings: [.init(code: Self.observedBeforeAdoption,
                                   detail: "The project started tagging this milestone at \(since); earlier runs are not back-filled.")],
                               commands: [])
            } else if ReleaseTagPolicy.usesCounter(subject.milestone) {
                result = candidate(subject, policy: policy, facts: facts)
            } else {
                result = named(subject, policy: policy, facts: facts,
                               rcTagName: subject.milestone == .released ? rcTagName : nil)
            }
            // A report-only candidate is never created, so the release tag must not cite it.
            if subject.milestone == .submittedForReview {
                rcTagName = [.blocked, .reportOnly].contains(result.status) ? nil : result.tagName
            }
            plans.append(result)
        }
        return plans
    }

    // MARK: Milestones

    private static func candidate(
        _ subject: ReleaseTagSubject, policy: ReleaseTagPolicy, facts: ReleaseTagRepositoryFacts
    ) -> ReleaseTagMilestonePlan {
        guard let template = policy.template(for: subject.milestone) else {
            return .init(milestone: subject.milestone, status: .notDeclared, tagName: nil,
                         target: subject.sourceCommit, message: nil, matchedBy: nil, remote: "unchecked",
                         findings: [], commands: [])
        }
        let patterns = policy.names(for: subject.milestone).map { counterPattern($0, subject) }
        func matchesName(_ name: String) -> Bool {
            patterns.contains { (try? $0.wholeMatch(in: name)) != nil }
        }
        func counter(_ name: String) -> Int? {
            patterns.lazy.compactMap { pattern in
                (try? pattern.wholeMatch(in: name)).flatMap { Int($0.output.1) }
            }.first
        }
        let existing = facts.localTags.compactMap { tag -> (tag: ReleaseTagRepositoryFacts.LocalTag, n: Int)? in
            guard let n = counter(tag.name) else { return nil }
            return (tag, n)
        }.sorted { $0.n < $1.n }
        // One counter tag per run and milestone, identified by an explicit run marker.
        if let ambiguous = existing.first(where: {
            let ids = runIDs(in: $0.tag.message)
            return ids.count > 1 && ids.contains(subject.runID.lowercased())
        }) {
            return .init(milestone: subject.milestone, status: .blocked, tagName: ambiguous.tag.name,
                         target: subject.sourceCommit, message: nil, matchedBy: nil,
                         remote: remoteState(ambiguous.tag, facts),
                         findings: [.init(code: "conflicting_run_markers",
                             detail: "The pre-release tag \(ambiguous.tag.name) claims this run and another run; resolve its identity before proceeding.")], commands: [])
        }
        let sameRun = existing.filter { runIDs(in: $0.tag.message).contains(subject.runID.lowercased()) }
        if let found = sameRun.first(where: { remoteState($0.tag, facts) == "verified" }) ?? sameRun.first {
            let unseenAlternative = patterns.count > 1 && remoteState(found.tag, facts) == "missing"
                && facts.remoteTags?.contains { remote in
                    remote.target == subject.sourceCommit && matchesName(remote.name)
                        && !facts.localTags.contains { $0.name == remote.name }
                } == true
            if !unseenAlternative {
                return existingTag(subject, found.tag, matchedBy: "run_id", policy: policy, facts: facts)
            }
        }
        // The version already shipped from this commit: a pre-release tag now
        // would be history rewritten after the fact.
        let finalNames = policy.names(for: .released).map { render(name: $0, subject, n: nil) }
        if let final = finalNames.lazy.compactMap({ name in
            facts.localTags.first { $0.name == name && $0.target == subject.sourceCommit }
        }).first
        {
            let last = existing.last { $0.tag.target == subject.sourceCommit }?.tag
            let remote = remoteState(final, facts)
            guard remote == "verified" else {
                return .init(milestone: subject.milestone, status: .blocked, tagName: last?.name,
                             target: subject.sourceCommit, message: nil, matchedBy: "final_tag_exists",
                             remote: remote,
                             findings: [.init(code: remote == "differs" ? "remote_tag_differs" : "final_tag_unverified",
                                 detail: "The final tag \(final.name) must be verified on \(policy.remote) before it completes this pre-release tag.")], commands: [])
            }
            return .init(milestone: subject.milestone, status: .done, tagName: last?.name,
                         target: subject.sourceCommit, message: nil, matchedBy: "final_tag_exists",
                         remote: remote, findings: [], commands: [])
        }
        if let final = finalNames.lazy.compactMap({ name in facts.remoteTags?.first { $0.name == name } }).first {
            let matches = final.target == subject.sourceCommit
            return .init(milestone: subject.milestone,
                         status: matches ? (subject.permission == .act ? .needsFetch : .reportOnly) : .blocked,
                         tagName: nil, target: subject.sourceCommit, message: nil, matchedBy: nil,
                         remote: matches ? "verified" : "differs",
                         findings: [.init(code: matches ? "local_tags_stale" : "tag_points_elsewhere",
                             detail: "The remote final tag \(final.name) is not present locally; inspect it before allocating another pre-release tag.")],
                         commands: matches && subject.permission == .act ? [fetchCommand(policy, facts)] : [])
        }
        let (n, overflow) = (existing.last?.n ?? 0).addingReportingOverflow(1)
        guard !overflow else {
            return .init(milestone: subject.milestone, status: .blocked, tagName: nil,
                         target: subject.sourceCommit, message: nil, matchedBy: nil, remote: "unchecked",
                         findings: [.init(code: "tag_counter_exhausted",
                             detail: "The pre-release counter cannot be advanced for this version.")], commands: [])
        }
        let name = render(name: template.name, subject, n: n)
        return propose(subject, name: name, template: template, n: n, rcTagName: nil, policy: policy, facts: facts,
                       matchesTag: matchesName)
    }

    /// Milestones whose tag name is fully determined: the build tag and the final tag.
    private static func named(
        _ subject: ReleaseTagSubject, policy: ReleaseTagPolicy, facts: ReleaseTagRepositoryFacts,
        rcTagName: String?
    ) -> ReleaseTagMilestonePlan {
        guard let template = policy.template(for: subject.milestone) else {
            return .init(milestone: subject.milestone, status: .notDeclared, tagName: nil,
                         target: subject.sourceCommit, message: nil, matchedBy: nil, remote: "unchecked",
                         findings: [], commands: [])
        }
        let name = render(name: template.name, subject, n: nil)
        let names = policy.names(for: subject.milestone).map { render(name: $0, subject, n: nil) }
        if let tag = names.lazy.compactMap({ name in facts.localTags.first { $0.name == name } }).first,
           tag.name == name || facts.remoteTags?.contains(where: { $0.name == name }) != true {
            return existingTag(subject, tag, matchedBy: "name", policy: policy, facts: facts)
        }
        return propose(subject, name: name, template: template, n: nil, rcTagName: rcTagName,
                       policy: policy, facts: facts, matchesTag: { names.contains($0) })
    }

    private static func existingTag(
        _ subject: ReleaseTagSubject, _ tag: ReleaseTagRepositoryFacts.LocalTag, matchedBy: String,
        policy: ReleaseTagPolicy, facts: ReleaseTagRepositoryFacts
    ) -> ReleaseTagMilestonePlan {
        func plan(_ status: ReleaseTagMilestonePlan.Status, _ findings: [ReleaseTagMilestonePlan.Finding] = [],
                  _ commands: [[String]] = []) -> ReleaseTagMilestonePlan {
            let reportOnly = subject.permission != .act && [.pushPending, .needsFetch].contains(status)
            return .init(milestone: subject.milestone, status: reportOnly ? .reportOnly : status, tagName: tag.name, target: subject.sourceCommit,
                  message: nil, matchedBy: matchedBy, remote: remoteState(tag, facts), findings: findings,
                  commands: reportOnly ? [] : commands)
        }
        guard tag.target == subject.sourceCommit else {
            return plan(.blocked, [.init(code: "tag_points_elsewhere",
                detail: "\(tag.name) points at \(tag.target), not the sealed source commit \(subject.sourceCommit).")])
        }
        switch remoteState(tag, facts) {
        case "verified":
            return plan(.done)
        case "missing":
            let stale = baseFindings(subject, policy: policy, facts: facts)
            if !stale.isEmpty { return plan(.needsFetch, stale, [fetchCommand(policy, facts)]) }
            guard onAllowedBranch(facts) else { return plan(.blocked, [notOnBase(subject, policy)]) }
            guard subject.permission == .act else { return plan(.reportOnly) }
            return plan(.pushPending, [], [pushCommand(policy, tag.name)])
        case "differs":
            return plan(.blocked, [.init(code: "remote_tag_differs",
                detail: "The remote \(tag.name) is a different object than the local tag; never force it.")])
        default:
            return plan(.blocked, [.init(code: "remote_unreachable",
                detail: "The remote \(policy.remote) could not be listed, so the tag cannot be verified.")])
        }
    }

    private static func propose(
        _ subject: ReleaseTagSubject, name: String, template: ReleaseTagPolicy.Template, n: Int?,
        rcTagName: String?, policy: ReleaseTagPolicy, facts: ReleaseTagRepositoryFacts,
        matchesTag: (String) -> Bool
    ) -> ReleaseTagMilestonePlan {
        var message = render(message: template.message, subject, tagName: name, n: n, rcTagName: rcTagName,
                             timeZone: policy.timeZone)
        func plan(_ status: ReleaseTagMilestonePlan.Status, _ findings: [ReleaseTagMilestonePlan.Finding],
                  _ commands: [[String]], remote: String) -> ReleaseTagMilestonePlan {
            let reportOnly = subject.permission != .act && [.ready, .needsFetch].contains(status)
            return .init(milestone: subject.milestone, status: reportOnly ? .reportOnly : status, tagName: name, target: subject.sourceCommit,
                  message: message, matchedBy: nil, remote: remote, findings: findings, commands: reportOnly ? [] : commands)
        }
        if ReleaseTagPolicy.usesCounter(subject.milestone) {
            let ids = runIDs(in: message)
            guard ids.subtracting([subject.runID.lowercased()]).isEmpty else {
                return plan(.blocked, [.init(code: "conflicting_run_markers",
                    detail: "The pre-release template renders a marker for another run; correct the template before proceeding.")], [], remote: "unchecked")
            }
            // Missing or conditionally dropped markers are restored only
            // after confirming the template makes no conflicting claim.
            if ids.isEmpty { message += (message.isEmpty ? "" : "\n") + "run \(subject.runID)" }
        }
        let fetch = [fetchCommand(policy, facts)]
        guard let remoteTags = facts.remoteTags else {
            return plan(.blocked, [.init(code: "remote_unreachable",
                detail: "The remote \(policy.remote) could not be listed; nothing is proposed without it.")],
                [], remote: "unchecked")
        }
        var stale: [ReleaseTagMilestonePlan.Finding] = []
        let localNames = Set(facts.localTags.map(\.name))
        let unseen = remoteTags.filter { remote in
            !localNames.contains(remote.name)
                && matchesTag(remote.name)
        }
        if !unseen.isEmpty {
            stale.append(.init(code: "local_tags_stale",
                detail: "The remote has \(unseen.map(\.name).sorted().joined(separator: ", ")) that this checkout lacks."))
        }
        stale += baseFindings(subject, policy: policy, facts: facts)
        if !stale.isEmpty { return plan(.needsFetch, stale, fetch, remote: "missing") }
        guard onAllowedBranch(facts) else { return plan(.blocked, [notOnBase(subject, policy)], [], remote: "missing") }
        guard subject.permission == .act else { return plan(.reportOnly, [], [], remote: "missing") }
        return plan(.ready, [], [
            ["git", "tag", "--annotate", "--cleanup=whitespace", "--message", message, name, subject.sourceCommit],
            pushCommand(policy, name),
        ], remote: "missing")
    }

    // MARK: Helpers

    private static func runIDs(in message: String) -> Set<String> {
        Set(message.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "run",
                  let id = UUID(uuidString: String(fields[1])) else { return nil }
            return id.uuidString.lowercased()
        })
    }

    /// Exact release branch names are fetched only while the remote lists
    /// them; a deleted branch would otherwise fail every fetch.
    private static func fetchCommand(_ policy: ReleaseTagPolicy, _ facts: ReleaseTagRepositoryFacts) -> [String] {
        let listed = Set(facts.releaseBranches.map(\.name))
        let branches = [policy.baseBranch] + policy.releaseBranches.filter { $0.contains("*") || listed.contains($0) }
        return ["git", "fetch", "--tags", policy.remote]
            + branches.map { "refs/heads/\($0):refs/remotes/\(policy.remote)/\($0)" }
    }

    /// The commit is on the fresh base, or on a fresh release branch.
    private static func onAllowedBranch(_ facts: ReleaseTagRepositoryFacts) -> Bool {
        facts.commitOnBase == true || facts.releaseBranches.contains {
            $0.containsCommit == true && $0.localHead == $0.remoteHead
        }
    }

    private static func notOnBase(_ subject: ReleaseTagSubject, _ policy: ReleaseTagPolicy) -> ReleaseTagMilestonePlan.Finding {
        let branches = ([policy.baseBranch] + policy.releaseBranches).map { "\(policy.remote)/\($0)" }
        return .init(code: "commit_not_on_base",
                     detail: "\(subject.sourceCommit) is not on \(branches.joined(separator: " or ")).")
    }

    private static func baseFindings(
        _ subject: ReleaseTagSubject, policy: ReleaseTagPolicy, facts: ReleaseTagRepositoryFacts
    ) -> [ReleaseTagMilestonePlan.Finding] {
        var findings: [ReleaseTagMilestonePlan.Finding] = []
        if facts.remoteBaseHead == nil || facts.localBaseHead != facts.remoteBaseHead {
            findings.append(.init(code: "base_ref_stale",
                detail: "refs/remotes/\(policy.remote)/\(policy.baseBranch) is not the remote's current head."))
        }
        let stale = facts.releaseBranches.filter { $0.localHead != $0.remoteHead }.map(\.name)
        if !stale.isEmpty {
            findings.append(.init(code: "release_branch_stale",
                detail: "Local release branch refs are not the remote heads: \(stale.joined(separator: ", "))."))
        }
        if !facts.commitPresent {
            findings.append(.init(code: "commit_missing_locally",
                detail: "The sealed source commit \(subject.sourceCommit) is not in this checkout."))
        }
        return findings
    }

    private static func pushCommand(_ policy: ReleaseTagPolicy, _ name: String) -> [String] {
        ["git", "push", policy.remote, "refs/tags/\(name)"]
    }

    private static func remoteState(_ tag: ReleaseTagRepositoryFacts.LocalTag, _ facts: ReleaseTagRepositoryFacts) -> String {
        guard let remoteTags = facts.remoteTags else { return "unchecked" }
        guard let remote = remoteTags.first(where: { $0.name == tag.name }) else { return "missing" }
        return remote.objectID == tag.objectID && remote.target == tag.target ? "verified" : "differs"
    }

    private static func counterPattern(_ template: String, _ subject: ReleaseTagSubject) -> Regex<(Substring, Substring)> {
        var source = ""
        var rest = Substring(template)
        while let match = rest.firstMatch(of: #/\{([A-Za-z:]+)\}/#) {
            source += NSRegularExpression.escapedPattern(for: String(rest[..<match.range.lowerBound]))
            switch match.output.1 {
            case "marketingVersion": source += NSRegularExpression.escapedPattern(for: subject.marketingVersion)
            case "build": source += NSRegularExpression.escapedPattern(for: subject.build)
            default: source += "([1-9][0-9]*)"
            }
            rest = rest[match.range.upperBound...]
        }
        source += NSRegularExpression.escapedPattern(for: String(rest))
        // Validated templates always contain exactly one {n}.
        return (try? Regex(source, as: (Substring, Substring).self)) ?? #/(?!)()/#
    }

    private static func render(name template: String, _ subject: ReleaseTagSubject, n: Int?) -> String {
        ReleaseTagPolicy.replacingTokens(in: template) { token in
            switch token {
            case "marketingVersion": subject.marketingVersion
            case "build": subject.build
            default: n.map(String.init) ?? ""
            }
        }
    }

    static func render(
        message lines: [String], _ subject: ReleaseTagSubject, tagName: String, n: Int?,
        rcTagName: String?, timeZone: String
    ) -> String {
        let date = date(subject.appleTimestamp ?? subject.occurredAt, timeZone: timeZone)
        func value(_ token: String) -> String? {
            switch token {
            case "tagName": tagName
            case "marketingVersion": subject.marketingVersion
            case "build": subject.build
            case "n": n.map(String.init)
            case "runID": subject.runID
            case "planHash": subject.planHash
            case "predecessorPlanHash": subject.predecessorPlanHash
            case "predecessorRunID": subject.predecessorRunID
            case "date": date
            case "appleTimestamp": subject.appleTimestamp
            case "occurredAt": subject.occurredAt
            case "sourceCommit": subject.sourceCommit
            case "releaseNotes": subject.releaseNotes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            case "rcTagName": rcTagName
            case "if:promotion", "if:sameBuildAsPredecessor": subject.predecessorPlanHash == nil ? nil : ""
            default: nil
            }
        }
        return lines.compactMap { line -> String? in
            let tokens = ReleaseTagPolicy.tokens(in: line)
            guard tokens.allSatisfy({ value($0) != nil }) else { return nil }
            return ReleaseTagPolicy.replacingTokens(in: line) { value($0) ?? "" }
        }.joined(separator: "\n")
    }

    static func instant(_ timestamp: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: timestamp) ?? {
            parser.formatOptions = [.withInternetDateTime]
            return parser.date(from: timestamp)
        }()
    }

    static func date(_ timestamp: String, timeZone: String) -> String? {
        guard let instant = instant(timestamp), let zone = TimeZone(identifier: timeZone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
