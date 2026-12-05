import Foundation

/// Separate from Apple release grants.
public struct ReleaseCompletionPolicy: Codable, Equatable, Sendable {
    public enum GitHubMode: String, Codable, Sendable { case disabled, draft, publish }
    public let githubRelease: GitHubMode
    /// For counter tags only; build tags never get a GitHub Release.
    public let githubPrerelease: GitHubMode
    public let notesFile: String?
    public let assets: [String]

    public init(githubRelease: GitHubMode, githubPrerelease: GitHubMode = .disabled, notesFile: String? = nil, assets: [String] = []) {
        self.githubRelease = githubRelease; self.githubPrerelease = githubPrerelease; self.notesFile = notesFile; self.assets = assets
    }
    enum CodingKeys: String, CodingKey { case githubRelease, githubPrerelease, notesFile, assets }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        githubRelease = try values.decode(GitHubMode.self, forKey: .githubRelease)
        githubPrerelease = try values.decodeIfPresent(GitHubMode.self, forKey: .githubPrerelease) ?? .disabled
        notesFile = try values.decodeIfPresent(String.self, forKey: .notesFile)
        assets = try values.decodeIfPresent([String].self, forKey: .assets) ?? []
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(githubRelease, forKey: .githubRelease)
        if githubPrerelease != .disabled { try values.encode(githubPrerelease, forKey: .githubPrerelease) }
        try values.encodeIfPresent(notesFile, forKey: .notesFile)
        try values.encode(assets, forKey: .assets)
    }
    public var issues: [String] {
        var issues: [String] = []
        for path in assets + (notesFile.map { [$0] } ?? []) {
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            let expanded = path.replacingOccurrences(of: "{marketingVersion}", with: "1")
                .replacingOccurrences(of: "{build}", with: "1")
            if path.isEmpty || path.hasPrefix("/") || path.hasPrefix("-")
                || components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
                || path.contains("#") || expanded.contains("{") || expanded.contains("}")
                || path.contains(where: { $0.isNewline || $0 == "\0" }) {
                issues.append("completion paths must be relative checkout files; only {marketingVersion} and {build} are supported")
            }
        }
        if Set(assets).count != assets.count { issues.append("completion assets must be distinct") }
        if githubRelease == .disabled && (!assets.isEmpty || notesFile != nil) {
            issues.append("disabled GitHub releases cannot declare notes or assets")
        }
        return issues
    }

    public func issues(repository: RepositoryIdentity) -> [String] {
        issues + ((githubRelease != .disabled || githubPrerelease != .disabled) && repository.githubRepository == nil
            ? ["GitHub Release completion requires a default-endpoint github.com repository; choose disabled completion for this Git host."] : [])
    }
}

public struct GitHubReleaseFacts: Decodable, Equatable, Sendable {
    public struct Asset: Decodable, Equatable, Sendable {
        public let name: String
        public let size: Int
        public let state: String
        public let digest: String?
    }
    public let tag_name: String
    public let draft: Bool
    public let prerelease: Bool
    public let html_url: String
    public let assets: [Asset]
    public let body: String?
}

public struct ReleaseCompletionItem: Encodable, Equatable, Sendable {
    public let kind: String
    public let milestone: String
    public let status: String
    public let summary: String
    public let commands: [[String]]
    public var shellCommands: [String] { commands.map { $0.map(ReleaseTagMilestonePlan.shellQuoted).joined(separator: " ") } }
    public var needsDecision: Bool { status == "needs_decision" || status == "blocked" || status == "report_only" }
    enum CodingKeys: String, CodingKey { case kind, milestone, status, summary, commands, shellCommands, needsDecision }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind, forKey: .kind); try values.encode(milestone, forKey: .milestone)
        try values.encode(status, forKey: .status); try values.encode(summary, forKey: .summary)
        try values.encode(commands, forKey: .commands); try values.encode(shellCommands, forKey: .shellCommands)
        try values.encode(needsDecision, forKey: .needsDecision)
    }
    public init(kind: String, milestone: String, status: String, summary: String, commands: [[String]] = []) {
        self.kind = kind; self.milestone = milestone; self.status = status; self.summary = summary; self.commands = commands
    }
}

public enum GitHubReleasePlanner {
    public struct LocalAsset: Equatable, Sendable {
        public let path: String
        public let name: String
        public let size: Int
        public let sha256: String
        public init(path: String, name: String, size: Int, sha256: String) {
            self.path = path; self.name = name; self.size = size; self.sha256 = sha256
        }
    }

    /// Offers only the next observable phase (draft, assets, publish), so a lost
    /// response is resolved by reads.
    public static func plan(task: ReleaseAgentTask, policy: ReleaseCompletionPolicy?,
                            tag: ReleaseTagMilestonePlan, releases: [GitHubReleaseFacts]?,
                            assets: [LocalAsset] = [], notesPath: String? = nil,
                            materialProblem: String? = nil, notesText: String? = nil) -> ReleaseCompletionItem {
        func item(_ status: String, _ summary: String, _ commands: [[String]] = []) -> ReleaseCompletionItem {
            .init(kind: "github_release", milestone: task.milestone.rawValue, status: status, summary: summary, commands: commands)
        }
        if task.milestone == .buildProcessed { return item("not_applicable", "Build tags never get a GitHub Release.") }
        if task.milestone != .released {
            return prerelease(task: task, policy: policy, tag: tag, releases: releases, item: item)
        }
        guard let policy else { return item("needs_decision", "Choose the project's GitHub Release policy using projects configure --section completion with a release goal.") }
        guard policy.issues.isEmpty else { return item("blocked", policy.issues.joined(separator: "; ")) }
        guard policy.githubRelease != .disabled else { return item("not_applicable", "Project policy does not use GitHub Releases.") }
        guard let identity = task.repository else { return item("blocked", "Project repository is unresolved.") }
        guard let githubRepository = identity.githubRepository else {
            return item("blocked", "The configured GitHub Release policy requires a default-endpoint github.com repository. Choose disabled completion for other Git hosts; Git tags remain available.")
        }
        let repository = identity.host + "/" + githubRepository
        if tag.findings.contains(where: { $0.code == ReleaseTagPlanner.observedBeforeAdoption }) {
            return item("not_applicable", "The release predates the project's final tag; no GitHub Release is planned.")
        }
        guard let tagName = tag.tagName else { return item("blocked", "Final tag is unresolved.") }
        guard tag.status == .done else {
            return item([.blocked, .notDeclared].contains(tag.status) ? "blocked" : "waiting_for_tag", "Verify the final tag on the remote before creating or publishing its GitHub Release.")
        }
        guard let releases else { return item("unknown", "GitHub Release observation is incomplete; retry the read before any write.") }
        let matches = releases.filter { $0.tag_name == tagName }
        guard matches.count <= 1 else { return item("blocked", "Multiple GitHub Releases claim the final tag.") }
        if let materialProblem { return item("blocked", materialProblem) }
        guard assets.count == policy.assets.count, Set(assets.map(\.name)).count == assets.count,
              policy.notesFile == nil || (notesPath != nil && notesText != nil) else {
            return item("blocked", "Declared release notes or assets have not been verified.")
        }
        var commands: [[String]] = []
        let summary: String
        if let release = matches.first {
            guard !release.prerelease else { return item("blocked", "The final tag belongs to a prerelease; resolve its intent before changing it.") }
            var missing: [LocalAsset] = []
            for asset in assets {
                let existing = release.assets.filter { $0.name == asset.name }
                guard existing.count <= 1 else { return item("blocked", "Duplicate remote release asset: \(asset.name).") }
                if let remote = existing.first {
                    guard remote.state == "uploaded", remote.size == asset.size,
                          remote.digest == "sha256:" + asset.sha256 else {
                        return item("blocked", "Release asset differs or lacks checksum evidence: \(asset.name). Never overwrite automatically.")
                    }
                } else { missing.append(asset) }
            }
            if !release.draft {
                guard policy.githubRelease != .draft else { return item("blocked", "A public release already exists under a draft-only policy; resolve the visibility decision.") }
                if let notesText, release.body?.trimmingCharacters(in: .whitespacesAndNewlines) != notesText.trimmingCharacters(in: .whitespacesAndNewlines) {
                    return item("blocked", "Published release notes differ from the declared notes file; decide how to repair the public release.")
                }
                guard missing.isEmpty else { return item("blocked", "Published release is missing declared assets; decide how to repair the public release.") }
                return item("done", "Published GitHub Release and declared assets verified: \(release.html_url)")
            }
            if let notesPath, let notesText,
               release.body?.trimmingCharacters(in: .whitespacesAndNewlines) != notesText.trimmingCharacters(in: .whitespacesAndNewlines) {
                commands = [["gh", "release", "edit", tagName, "--repo", repository, "--notes-file", notesPath]]
                summary = "Synchronize the existing draft's declared release notes, then check again."
            } else if !missing.isEmpty {
                commands = missing.map { ["gh", "release", "upload", tagName, "--repo", repository, "--", $0.path] }
                summary = "Upload missing assets to the existing draft, then check again."
            } else if policy.githubRelease == .publish {
                commands = [["gh", "release", "edit", tagName, "--repo", repository, "--draft=false"]]
                summary = "Draft and declared assets are verified; publish, then check again."
            } else { return item("done", "GitHub Release draft and declared assets verified: \(release.html_url)") }
        } else {
            var create = ["gh", "release", "create", tagName, "--repo", repository, "--verify-tag", "--draft", "--title", tagName]
            if let notesPath { create += ["--notes-file", notesPath] } else { create += ["--generate-notes"] }
            commands = [create]
            summary = "Create a draft from the verified final tag, then check before uploading or publishing."
        }
        guard task.followUp.permission == .act else { return item("report_only", summary + " Project follow-up permission requires a decision.") }
        return item("ready", summary, commands)
    }

    /// Counter tags publish generated notes without declared assets; declared
    /// notes and assets belong to the final release.
    private static func prerelease(task: ReleaseAgentTask, policy: ReleaseCompletionPolicy?, tag: ReleaseTagMilestonePlan,
                                   releases: [GitHubReleaseFacts]?,
                                   item: (String, String, [[String]]) -> ReleaseCompletionItem) -> ReleaseCompletionItem {
        guard let policy, policy.githubPrerelease != .disabled else {
            return item("not_applicable", "Project policy does not publish GitHub pre-releases.", [])
        }
        guard policy.issues.isEmpty else { return item("blocked", policy.issues.joined(separator: "; "), []) }
        guard let identity = task.repository else { return item("blocked", "Project repository is unresolved.", []) }
        guard let githubRepository = identity.githubRepository else {
            return item("blocked", "The configured GitHub pre-release policy requires a default-endpoint github.com repository. Choose disabled pre-releases for other Git hosts; Git tags remain available.", [])
        }
        let repository = identity.host + "/" + githubRepository
        if tag.status == .notDeclared {
            return item("not_applicable", "The tag policy skips this milestone; no GitHub pre-release is planned.", [])
        }
        if tag.status == .done, tag.matchedBy == "final_tag_exists" {
            return item("not_applicable", "The final tag completes this milestone; no GitHub pre-release is planned.", [])
        }
        guard let tagName = tag.tagName else { return item("blocked", "Pre-release tag is unresolved.", []) }
        guard tag.verifiedTagName != nil else {
            return item(tag.status == .blocked ? "blocked" : "waiting_for_tag",
                        "Verify the pre-release tag on the remote before creating or publishing its GitHub pre-release.", [])
        }
        guard let releases else { return item("unknown", "GitHub Release observation is incomplete; retry the read before any write.", []) }
        let matches = releases.filter { $0.tag_name == tagName }
        guard matches.count <= 1 else { return item("blocked", "Multiple GitHub Releases claim the pre-release tag.", []) }
        let commands: [[String]], summary: String
        if let release = matches.first {
            guard release.prerelease else {
                return item("blocked", "The pre-release tag belongs to a full release; resolve its intent before changing it.", [])
            }
            if !release.draft {
                guard policy.githubPrerelease != .draft else {
                    return item("blocked", "A public pre-release already exists under a draft-only policy; resolve the visibility decision.", [])
                }
                return item("done", "Published GitHub pre-release verified: \(release.html_url)", [])
            }
            guard policy.githubPrerelease == .publish else {
                return item("done", "GitHub pre-release draft verified: \(release.html_url)", [])
            }
            commands = [["gh", "release", "edit", tagName, "--repo", repository, "--draft=false"]]
            summary = "Pre-release draft is verified; publish, then check again."
        } else {
            commands = [["gh", "release", "create", tagName, "--repo", repository, "--verify-tag", "--draft", "--prerelease",
                         "--title", tagName, "--generate-notes"]]
            summary = "Create a pre-release draft from the verified tag, then check before publishing."
        }
        guard task.followUp.permission == .act else { return item("report_only", summary + " Project follow-up permission requires a decision.", []) }
        return item("ready", summary, commands)
    }
}
