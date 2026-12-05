import PellarASC
import PellarCore
import Testing

@Suite("Public credential identity without loading signing keys")
struct ASCCredentialIdentityTests {
    @Test("flags, environment and selected profile have execution precedence without private-key reads")
    func identityOnly() throws {
        try ASCOverrides.$environment.withValue(["HOME": "/nonexistent", "ASC_ISSUER_ID": "env-issuer", "ASC_KEY_ID": "ENVKEY0001", "ASC_PRIVATE_KEY_PATH": "/cannot-read-this.p8"]) {
            let profile = ASCLocalProfile(name: "synthetic", identity: .team(issuerID: "local-issuer", keyID: "LOCALKEY01"), privateKeyPath: "/missing-profile.p8")
            let flagIdentity = try ASCCredentialsResolver.identity(flags: .init(issuerID: "flag-issuer", keyID: "FLAGKEY001", localProfile: profile))
            let environmentIdentity = try ASCCredentialsResolver.identity(flags: .init(localProfile: profile))
            #expect(flagIdentity == .team(issuerID: "flag-issuer", keyID: "FLAGKEY001"))
            #expect(environmentIdentity == .team(issuerID: "env-issuer", keyID: "ENVKEY0001"))
        }
        try ASCOverrides.$environment.withValue(["HOME": "/nonexistent"]) {
            let profile = ASCLocalProfile(name: "synthetic", identity: .team(issuerID: "local-issuer", keyID: "LOCALKEY01"), privateKeyPath: "/missing-profile.p8")
            let identity = try ASCCredentialsResolver.identity(flags: .init(localProfile: profile))
            #expect(identity == .team(issuerID: "local-issuer", keyID: "LOCALKEY01"))
            #expect(throws: OpsError.self) { _ = try ASCCredentialsResolver.identity(flags: .init()) }
        }
    }

    @Test("setup can resolve the selected identity and key path without using ambient overrides")
    func exactProfileIgnoresOverrides() throws {
        let profile = ASCLocalProfile(name: "selected", identity: .team(issuerID: "local-issuer", keyID: "LOCALKEY01"),
                                     privateKeyPath: "/selected-key.p8")
        let environment = ["ASC_CONFIG_PATH": "/missing-override.json", "ASC_ISSUER_ID": "ambient-issuer",
                           "ASC_KEY_ID": "ENVKEY0001", "ASC_PRIVATE_KEY_PATH": "/override-key.p8"]
        try ASCOverrides.$environment.withValue(environment) {
            let flags = ASCCredentialFlags(exactProfile: profile)
            let identity = try ASCCredentialsResolver.identity(flags: flags)
            let keyPath = try ASCCredentialsResolver.privateKeyPath(flags: flags)
            #expect(identity == profile.identity)
            #expect(keyPath == profile.privateKeyPath)
            #expect(throws: OpsError.self) { try ASCCredentialsResolver.identity(flags: .init(localProfile: profile)) }
        }
    }
}
