import Foundation
import PellarCore
import Testing

@Suite("Canonical Git repository identity")
struct RepositoryIdentityTests {
    @Test("default HTTPS, SSH and scp endpoints have one identity", arguments: [
        "https://GitLab.Example.com/Division/mobile/app.git", "https://gitlab.example.com:443/Division/mobile/app",
        "ssh://git@gitlab.example.com:22/Division/mobile/app.git", "git@gitlab.example.com:Division/mobile/app.git",
        "gitlab.example.com:Division/mobile/app",
    ])
    func defaultEndpoint(remote: String) throws {
        #expect(try RepositoryIdentity.fromGitRemote(remote) == (try RepositoryIdentity(host: "gitlab.example.com", path: "Division/mobile/app")))
    }

    @Test("non-default endpoints include transport and port", arguments: [
        "ssh://git@gitlab.example.com:2222/group/app", "ssh://git@gitlab.example.com:2223/group/app",
        "https://gitlab.example.com:2222/group/app", "https://gitlab.example.com:8443/group/app",
    ])
    func nondefaultEndpoint(remote: String) throws {
        let identity = try RepositoryIdentity.fromGitRemote(remote)
        #expect(identity.endpoint != nil)
        #expect(identity != (try RepositoryIdentity(host: "gitlab.example.com", path: "group/app")))
        #expect(try JSONDecoder().decode(RepositoryIdentity.self, from: CanonicalJSON.data(for: identity)) == identity)
    }

    @Test("repository equality isolates host, endpoint and namespace")
    func isolatedIdentities() throws {
        let remotes = ["https://github.com/group/app", "https://gitlab.com/group/app",
                       "ssh://git@gitlab.com:2222/group/app", "https://gitlab.com:2222/group/app",
                       "https://github.com.attacker.invalid/group/app", "https://github.com/Group/app"]
        let identities = try remotes.map(RepositoryIdentity.fromGitRemote)
        for index in identities.indices {
            #expect(!identities.dropFirst(index + 1).contains(identities[index]))
        }
    }

    @Test("remote multiplicity is accepted only for equivalent identities")
    func multipleAddresses() throws {
        let repository = try RepositoryIdentity.fromGitRemotes([
            "git@gitlab.example.com:group/subgroup/app.git", "https://gitlab.example.com/group/subgroup/app",
        ])
        #expect(repository.path == "group/subgroup/app")
        #expect(throws: OpsError.self) { try RepositoryIdentity.fromGitRemotes([]) }
        #expect(throws: OpsError.self) {
            try RepositoryIdentity.fromGitRemotes(["https://github.com/group/app", "https://gitlab.com/group/app"])
        }
    }

    @Test("GitHub Release eligibility requires the exact default GitHub endpoint")
    func githubEligibility() throws {
        #expect(try RepositoryIdentity.fromGitRemote("git@github.com:group/app.git").githubRepository == "group/app")
        for remote in ["https://gitlab.com/group/app", "ssh://git@github.com:2222/group/app",
                       "https://github.example.com/group/app", "https://github.com/group/subgroup/app"] {
            let repository = try RepositoryIdentity.fromGitRemote(remote)
            #expect(repository.githubRepository == nil)
            #expect(!ReleaseCompletionPolicy(githubRelease: .draft).issues(repository: repository).isEmpty)
            #expect(ReleaseCompletionPolicy(githubRelease: .disabled).issues(repository: repository).isEmpty)
        }
    }

    @Test("unsupported or ambiguous addresses fail without echoing the input", arguments: [
        "/tmp/fixture.git", "file:///tmp/fixture.git", "owner/repository", "http://gitlab.com/group/app",
        "git@work-alias:group/app", "git@github.com-work:group/app.git", "ssh://git@gitlab.com-personal/group/app",
        "https://user:PRIVATE_PASSWORD@gitlab.com/group/app", "https://PRIVATE_PASSWORD:@gitlab.com/group/app",
        "ssh://git:PRIVATE_PASSWORD@gitlab.com/group/app", "https://gitlab.com/group/app?token=PRIVATE_PASSWORD",
        "https://gitlab.com/group/app#fragment", "https://gitlab.com/group/%2e%2e/app", "https://gitlab.com/group//app",
        "ssh://git@gitlab.com:65536/group/app", "ssh://git@gitlab.com:0/group/app",
        "git@gitlab.com:/group/app", "git@gitlab.com:group/../app", "https://gitlab.com/group/app//",
        "https://gitlab.com/group/~app", "https://gitlab.com/~/app",
    ])
    func invalidAddress(remote: String) {
        let error = #expect(throws: OpsError.self) { try RepositoryIdentity.fromGitRemote(remote) }
        #expect(error?.message.contains("PRIVATE_PASSWORD") == false)
        #expect(error?.message.contains(remote) == false)
    }

    @Test("an HTTPS username is dropped from the identity", arguments: [
        ("https://jdoe@bitbucket.org/team/app.git", "bitbucket.org", "team/app"),
        ("https://org@dev.azure.com/org/Proj/_git/app", "dev.azure.com", "org/Proj/_git/app"),
        ("https://deploy-bot@github.com/group/app", "github.com", "group/app"),
        ("https://" + String(repeating: "o", count: 50) + "@dev.azure.com/" + String(repeating: "o", count: 50) + "/Proj/_git/app",
         "dev.azure.com", String(repeating: "o", count: 50) + "/Proj/_git/app"),
    ])
    func httpsUsername(remote: String, host: String, path: String) throws {
        let identity = try RepositoryIdentity.fromGitRemote(remote)
        #expect(identity == (try RepositoryIdentity(host: host, path: path)))
        #expect(!String(decoding: try CanonicalJSON.data(for: identity), as: UTF8.self).contains("@"))
    }

    @Test("an HTTPS username that looks like a token is rejected without echoing it", arguments: [
        "ghp_" + String(repeating: "A", count: 36), "github_pat_11SYNTHETIC", "gho_SYNTHETIC", "glpat-SYNTHETIC",
        String(repeating: "0123456789abcdef", count: 3).prefix(40).description,
    ])
    func tokenUsername(user: String) {
        let error = #expect(throws: OpsError.self) { try RepositoryIdentity.fromGitRemote("https://\(user)@github.com/group/app.git") }
        #expect(error?.message.contains("access token") == true && error?.message.contains("git remote set-url") == true)
        #expect(error?.message.contains(user) == false)
    }

    @Test("a token prefix is rejected even when it repeats the first path segment")
    func prefixedNamespaceUsername() {
        let error = #expect(throws: OpsError.self) {
            try RepositoryIdentity.fromGitRemote("https://ghp_SYNTHETIC@dev.azure.com/ghp_SYNTHETIC/Proj/_git/app")
        }
        #expect(error?.message.contains("access token") == true)
    }

    @Test("one trailing slash is ignored", arguments: [
        "https://github.com/group/app/", "https://github.com/group/app.git/", "git@github.com:group/app/",
    ])
    func trailingSlash(remote: String) throws {
        #expect(try RepositoryIdentity.fromGitRemote(remote) == (try RepositoryIdentity(host: "github.com", path: "group/app")))
    }

    @Test("SSH config aliases are named with the fix", arguments: [
        ("git@github.com-work:group/app.git", "github.com-work", "probably github.com"),
        ("ssh://git@gitlab.example.com-personal/group/app", "gitlab.example.com-personal", "probably gitlab.example.com"),
        ("git@work-alias:group/app", "work-alias", "git remote set-url"),
    ])
    func sshAlias(remote: String, alias: String, hint: String) {
        let error = #expect(throws: OpsError.self) { try RepositoryIdentity.fromGitRemote(remote) }
        #expect(error?.message.contains("SSH host \(alias) ") == true)
        #expect(error?.message.contains(hint) == true)
        #expect(error?.message.contains("git remote set-url origin") == true)
    }

    @Test("a persisted alias host still decodes but names how to rebind it")
    func persistedAlias() throws {
        let stored = try JSONDecoder().decode(RepositoryIdentity.self, from: Data(#"{"host":"github.com-work","path":"group/app"}"#.utf8))
        let error = #expect(throws: OpsError.self) { try stored.requireNotSSHAlias(record: "sealed plan", rebind: "seal a new plan") }
        #expect(error?.message.contains("The sealed plan is bound to SSH config alias host github.com-work") == true)
        #expect(error?.message.contains("probably github.com") == true && error?.message.hasSuffix("then seal a new plan.") == true)
        try RepositoryIdentity(host: "github.com", path: "group/app").requireNotSSHAlias(record: "sealed plan", rebind: "seal a new plan")
        try RepositoryIdentity(host: "git.example.xn--p1ai", path: "group/app").requireNotSSHAlias(record: "sealed plan", rebind: "seal a new plan")
    }

    @Test("an internationalized top-level domain is not an alias")
    func punycodeHost() throws {
        #expect(try RepositoryIdentity.fromGitRemote("git@git.example.xn--p1ai:group/app").host == "git.example.xn--p1ai")
    }

    @Test("Bitbucket Server personal namespaces keep their tilde")
    func personalNamespace() throws {
        let identity = try RepositoryIdentity.fromGitRemote("ssh://git@bitbucket.example.com:7999/~jdoe/app.git")
        #expect(identity.path == "~jdoe/app" && identity.repositoryName == "app")
        #expect(try JSONDecoder().decode(RepositoryIdentity.self, from: CanonicalJSON.data(for: identity)) == identity)
        let https = try RepositoryIdentity.fromGitRemote("https://jdoe@bitbucket.example.com/scm/~jdoe/app.git")
        #expect(https.path == "scm/~jdoe/app" && https.repositoryName == "app" && https.endpoint == nil)
        #expect(https != identity)
        #expect(try JSONDecoder().decode(RepositoryIdentity.self, from: CanonicalJSON.data(for: https)) == https)
        #expect(try RepositoryIdentity.fromGitRemote("https://github.com/scm/app.git").path == "scm/app")
    }

    @Test("a tilde is only a Bitbucket namespace, never a repository or deeper segment", arguments: [
        "https://bitbucket.example.com/scm/~jdoe", "https://bitbucket.example.com/team/~jdoe/app.git",
        "git@bitbucket.example.com:group/~app.git", "https://bitbucket.example.com/scm/team/~app.git",
    ])
    func misplacedTilde(remote: String) {
        #expect(throws: OpsError.self) { try RepositoryIdentity.fromGitRemote(remote) }
    }

    @Test("persisted identity requires canonical fields and rejects legacy strings", arguments: [
        #""group/app""#,
        #"{"host":"GitHub.com","path":"group/app"}"#,
        #"{"host":"github.com","path":"group/app","endpoint":null}"#,
        #"{"host":"github.com","path":"group/app","endpoint":{"transport":"ssh","port":22}}"#,
        #"{"host":"github.com","path":"group/app","extra":"ignored"}"#,
        #"{"host":"github.com","path":"group/app","endpoint":{"transport":"ssh","port":2222,"extra":"ignored"}}"#,
    ])
    func strictPersistence(json: String) {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RepositoryIdentity.self, from: Data(json.utf8)) }
    }

    @Test("IPv6 hosts and a single Git transport suffix are canonicalized")
    func hostAndSuffix() throws {
        let ipv6 = try RepositoryIdentity.fromGitRemote("ssh://git@[2001:db8:0:0:0:0:0:1]:22/group/app.git")
        #expect(ipv6.host == "2001:db8::1" && ipv6.endpoint == nil)
        #expect(try RepositoryIdentity.fromGitRemote("git@[2001:db8::1]:group/app") == ipv6)
        #expect(try RepositoryIdentity.fromGitRemote("https://github.com/group/app.git.git").path == "group/app.git")
    }

    @Test("source repository is required and changes the sealed plan hash")
    func sealedRepository() throws {
        let url = try #require(Bundle.module.url(forResource: "pellar-release-plan-draft", withExtension: "json", subdirectory: "Fixtures"))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var source = try #require(object["source"] as? [String: Any])
        var plans: [ReleasePlan] = []
        for remote in ["https://github.com/group/app", "https://gitlab.com/group/app", "ssh://git@gitlab.com:2222/group/app"] {
            let repository = try RepositoryIdentity.fromGitRemote(remote)
            source["repository"] = try JSONSerialization.jsonObject(with: CanonicalJSON.data(for: repository))
            object["source"] = source
            let draft = try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
            plans.append(try ReleasePlanFactory.create(from: draft))
        }
        #expect(Set(plans.map(\.planHash)).count == 3)
        #expect(Set(plans.map { $0.source.commit }).count == 1)
        source.removeValue(forKey: "repository")
        object["source"] = source
        #expect(throws: (any Error).self) { try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object)) }
    }

    @Test("plan shape rejects unknown nested repository fields", arguments: ["repository", "endpoint"])
    func strictPlanRepositoryShape(level: String) throws {
        let url = try #require(Bundle.module.url(forResource: "pellar-release-plan-draft", withExtension: "json", subdirectory: "Fixtures"))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var source = try #require(object["source"] as? [String: Any])
        var endpoint: [String: Any] = ["transport": "ssh", "port": 2222]
        if level == "endpoint" { endpoint["unknown"] = true }
        var repository: [String: Any] = ["host": "gitlab.example.com", "path": "group/app", "endpoint": endpoint]
        if level == "repository" { repository["unknown"] = true }
        source["repository"] = repository
        object["source"] = source
        let error = #expect(throws: ReleasePlanValidationError.self) {
            try ReleasePlanFile.decodeDraft(JSONSerialization.data(withJSONObject: object))
        }
        let path = level == "repository" ? "$.source.repository.unknown" : "$.source.repository.endpoint.unknown"
        #expect(error?.issues.contains("unknown key at " + path) == true)
    }
}
